import Foundation

/**
 网关桥：管理「进程内网关」的生命周期。

 ── 它在整个架构里的位置 ────────────────────────────────────
 桌面端是「Tauri 壳 + 网关库 + 插件子进程」。iOS 上插件没法 spawn（AMFI 只认
 App 签名内的二进制），所以插件以**库**的形式链进来，网关与插件跑在同一个
 进程里 —— 这一层就是那个「把 Rust 静态库拉起来」的胶水。

 ── 为什么端口是固定的 34653 而不是内核分配的 0 ─────────────
 端口要写进 WebView 的全局变量，而 WebView 在 App 启动时就创建了 —— 拿不到
 「先起服务、再问端口」的顺序。所以钉一个高位冷门端口；被占用时顺延尝试
 一个小范围，最终地址由 `baseURL` 报出去。

 ── 为什么要同步起 ─────────────────────────────────────────
 界面第一帧就要 `fetch /api/…`，网关没起来时那一屏是满屏「无法连接网关」。
 首次启动实测 ~850ms（开库 + 读配置 + 登记插件包 + 插件握手是异步的），
 配一个启动图完全可接受；比让用户看到一屏错误好。
 */
@objc(GatewayBridge)
public final class GatewayBridge: NSObject {

    @objc public static let shared = GatewayBridge()

    /// 候选端口：固定首选 + 顺延范围。
    ///
    /// ── 为什么是 3066（临时） ──────────────────────────────────
    /// 桌面端默认端口是 3065；这里刻意错开一位，方便在同一台机器上用
    /// `curl 127.0.0.1:3066` 直接打手机上的网关做对照。
    /// **这是临时值**，后续会换回 34653 那一组高位端口 —— 高位段与桌面端
    /// 撞车的概率更低，也不会和常见的本地开发服务抢位置。
    private static let ports: [UInt16] = [3066, 3067, 3068, 3069, 3070]

    private(set) var port: UInt16 = 0
    private(set) var lastError: String?

    /// 网关基地址（`http://127.0.0.1:<port>`）；没起来时为 nil。
    var baseURL: String? {
        port == 0 ? nil : "http://127.0.0.1:\(port)"
    }

    /// 起网关。幂等：已经在跑就直接返回。
    /// - Parameter packDirectory: 随包内置的插件包目录（含 pack.json），可为 nil。
    @discardableResult
    func start(packDirectory: String?) -> Bool {
        if agent2api_ios_running() == 1, port != 0 { return true }

        // ── 配置目录 ────────────────────────────────────────────
        // 必须是沙盒内的可写路径。`Library/Application Support` 不会被
        // 「系统清理缓存」删掉，也不会被 iCloud 备份撑大（数据库和日志都在
        // 这里，备份体积会很难看）。
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let home = support.appendingPathComponent("Agent2API", isDirectory: true)
        try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        for candidate in Self.ports {
            let code = home.path.withCString { homePtr in
                if let pack = packDirectory {
                    return pack.withCString { packPtr in
                        agent2api_ios_start(homePtr, packPtr, candidate)
                    }
                }
                return agent2api_ios_start(homePtr, nil, candidate)
            }
            if code == 0 {
                port = candidate
                lastError = nil
                NSLog("[Gateway] 网关已启动 127.0.0.1:\(candidate)")
                return true
            }
            // -4 = 端口被占：换下一个候选。其余错误换端口也没用，直接收工。
            if code != -4 { break }
        }

        lastError = Self.readLastError() ?? "启动失败（未知原因）"
        NSLog("[Gateway] 启动失败：\(lastError ?? "")")
        return false
    }

    /// 停网关。App 被系统回收前调用；正常退到后台不必停（后台任务要继续跑）。
    func stop() {
        _ = agent2api_ios_stop()
        port = 0
    }

    private static func readLastError() -> String? {
        guard let raw = agent2api_ios_last_error() else { return nil }
        return String(cString: raw)
    }
}
