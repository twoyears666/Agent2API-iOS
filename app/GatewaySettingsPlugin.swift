import Foundation
import Capacitor

/**
 * 给前端暴露网关设置（目前只有监听端口）。
 *
 * ── 为什么用 Capacitor 插件而不是写 localStorage ──────────
 * 网关是在 WebView 创建**之前**启动的 —— Swift 拿不到 JS 的 localStorage。
 * 所以设置要落到一个 Swift 能读的沙盒文件里。Capacitor 插件正好是
 * JS ↔ Swift 的桥，前端调 `GatewaySettings.setPort({port})`，Swift 写文件，
 * 下次启动 Agent2API 时读同一个文件。
 *
 * 端口改动**重启生效**：运行中的 axum 监听已经绑死了，不能热切换。
 */
@objc(GatewaySettingsPlugin)
public class GatewaySettingsPlugin: CAPPlugin, CAPBridgedPlugin {
    public let identifier = "GatewaySettingsPlugin"
    public let jsName = "GatewaySettings"
    public let pluginMethods: [CAPPluginMethod] = [
        CAPPluginMethod(name: "setPort", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getPort", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "setJitMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getJitMode", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "restartGateway", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "getDocumentsPath", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "listBackups", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "beginBackupImport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "appendBackupImport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "finishBackupImport", returnType: CAPPluginReturnPromise),
        CAPPluginMethod(name: "discardBackupImport", returnType: CAPPluginReturnPromise),
    ]

    /// 端口配置文件：`Library/Application Support/Agent2API/gateway.port`
    /// 与配置目录同源（网关的 db 也在这里），卸载 App 时一起清掉。
    private static var portFile: URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Agent2API/gateway.port")
    }

    /// Swift 侧读端口（GatewayBridge 启动前调用）。
    /// 返回 nil 表示没配置过，用默认值。
    static func readPort() -> UInt16? {
        guard let text = try? String(contentsOf: portFile, encoding: .utf8),
              let port = UInt16(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              port >= 1024 else { return nil }
        return port
    }

    @objc func setPort(_ call: CAPPluginCall) {
        guard let value = call.getInt("port"), value >= 1024, value <= 65535 else {
            call.reject("端口必须是 1024–65535 之间的整数")
            return
        }
        do {
            try FileManager.default.createDirectory(
                at: Self.portFile.deletingLastPathComponent(),
                withIntermediateDirectories: true,
            )
            try String(value).write(to: Self.portFile, atomically: true, encoding: .utf8)
            call.resolve(["port": value, "restartRequired": true])
        } catch {
            call.reject("保存端口失败：\(error.localizedDescription)")
        }
    }

    /// JIT 性能模式（默认关：真实插件在 iOS 上 cranelift 会崩，pulley 稳定）
    @objc func setJitMode(_ call: CAPPluginCall) {
        guard let enabled = call.getBool("enabled") else {
            call.reject("缺少 enabled 参数")
            return
        }
        // 默认 JIT 开；存的是「关闭」标志，兼容旧版本没设置过的状态
        UserDefaults.standard.set(!enabled, forKey: "agent2api.wasm.nojit")
        call.resolve(["enabled": enabled, "restartRequired": true])
    }

    @objc func getJitMode(_ call: CAPPluginCall) {
        call.resolve(["enabled": !UserDefaults.standard.bool(forKey: "agent2api.wasm.nojit")])
    }

    /// 主动重启网关（前端检测到连续请求失败时调用）。
    /// 与前台自愈走同一条路径：`ensureRunning` 发现没跑就重新拉起。
    @objc func restartGateway(_ call: CAPPluginCall) {
        DispatchQueue.global(qos: .userInitiated).async {
            let ok = GatewayBridge.shared.ensureRunning()
            DispatchQueue.main.async {
                call.resolve([
                    "ok": ok,
                    "base": GatewayBridge.shared.baseURL ?? NSNull(),
                    "error": GatewayBridge.shared.lastError ?? NSNull(),
                ])
            }
        }
    }

    @objc func getPort(_ call: CAPPluginCall) {
        call.resolve([
            "port": Self.readPort() ?? 3066,
            "running": GatewayBridge.shared.baseURL ?? NSNull(),
        ])
    }

    /// 整库备份的落盘目录：`Documents/Agent2API`。
    ///
    /// ── 为什么走原生而不是让前端存 Blob ────────────────────────
    /// 电脑端备份是「选一个路径，网关自己写文件」；iOS 上 WKWebView 没有
    /// 目录选择器，`<a download>` 存下来的 Blob 也进不了「文件」App。
    /// 而网关与 App 同进程、没有沙箱限制，`/api/backup/export` 收一个绝对
    /// 路径就能直接写 —— 所以只要把 Documents 的真实路径告诉前端即可。
    ///
    /// 目录必须是 Documents：Info.plist 里 `UIFileSharingEnabled` 与
    /// `LSSupportsOpeningDocumentsInPlace` 都为 true，只有 Documents 会出现在
    /// 「文件 → 我的 iPad → Agent2API」里，用户才能把它拷进电脑或从电脑拷回来。
    /// Library/Application Support 不行 —— 那里对用户不可见。
    ///
    /// 目录在这里就建好：网关的导出只负责写文件，不保证逐级建目录。
    @objc func getDocumentsPath(_ call: CAPPluginCall) {
        let directory = Self.backupDirectory()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            call.reject("创建备份目录失败：\(error.localizedDescription)")
            return
        }
        call.resolve(["path": directory.path])
    }

    /// 备份目录（`Documents/Agent2API`），供两个方法共用。
    private static func backupDirectory() -> URL {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("Agent2API", isDirectory: true)
    }

    /// 列出备份目录里可恢复的文件（`.a2ab` / 旧版 `.sql`）。
    ///
    /// ── 为什么不是「让用户选任意文件」──────────────────────────
    /// 网页里 `<input type=file>` 拿到的是 File 对象，**没有真实路径**，
    /// 只能把字节 multipart 传给 `/api/backup/upload`。实测那条端点在
    /// iOS 上会把整个网关卡死（200 字节的包也一样：TCP 能连，所有 HTTP
    /// 请求一起挂住，只能重启 App）。而 `/api/backup/import` 收绝对路径
    /// 走得好好的 —— 与电脑端「选路径导入」也是同一语义。
    ///
    /// 所以这里把目录列给前端选：用户先用「文件」App 把电脑端导出的
    /// .a2ab 拷进「我的 iPad → Agent2API」，再在设置里挑。
    @objc func listBackups(_ call: CAPPluginCall) {
        let directory = Self.backupDirectory()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
        )) ?? []
        var files: [[String: Any]] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "a2ab" || ext == "sql" else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == false { continue }
            files.append([
                "name": url.lastPathComponent,
                "path": url.path,
                "size": values?.fileSize ?? 0,
                "modified": Int(((values?.contentModificationDate ?? Date()).timeIntervalSince1970) * 1000),
            ])
        }
        // 新的在前：用户刚拷进来的那个最可能在最上面
        files.sort { ($0["modified"] as? Int ?? 0) > ($1["modified"] as? Int ?? 0) }
        call.resolve(["files": files, "directory": directory.path])
    }

    /* ─── 从系统文件选择器导入：分块写入临时文件 ───────────────
     *
     * ── 为什么不让前端直接上传 ──────────────────────────────
     * 网页里选完文件拿到的是 File 对象，没有真实路径，只能把字节传给
     * `/api/backup/upload`。实测那条端点在 iOS 上会把整个网关卡死
     * （multipart 和原始字节都卡：TCP 能连、所有 HTTP 请求一起挂住，
     * 只能重启 App）。而 `/api/backup/import` 收绝对路径一切正常。
     *
     * 所以这里把「选中的文件」分块落到临时目录，再把路径交给网关。
     * 分块是为了不把上百 MB 的备份一次性塞进 JS 桥（base64 会再涨 1/3）。
     */

    private static let importLock = NSLock()
    private static var importHandles: [String: FileHandle] = [:]
    private static var importPaths: [String: URL] = [:]

    /// 开一个导入会话，返回 token 与最终路径（路径带 .a2ab，网关按扩展名校验）。
    @objc func beginBackupImport(_ call: CAPPluginCall) {
        let token = UUID().uuidString
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("agent2api-import-\(token).a2ab")
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            call.reject("无法创建导入临时文件")
            return
        }
        do {
            let handle = try FileHandle(forWritingTo: url)
            Self.importLock.lock()
            Self.importHandles[token] = handle
            Self.importPaths[token] = url
            Self.importLock.unlock()
            call.resolve(["token": token, "path": url.path])
        } catch {
            call.reject("打开导入临时文件失败：\(error.localizedDescription)")
        }
    }

    /// 追加一块（base64）。前端按 2 MiB 切片，避免一次塞爆桥。
    @objc func appendBackupImport(_ call: CAPPluginCall) {
        guard let token = call.getString("token"),
              let encoded = call.getString("data"),
              let bytes = Data(base64Encoded: encoded) else {
            call.reject("分块数据无效")
            return
        }
        Self.importLock.lock()
        let handle = Self.importHandles[token]
        Self.importLock.unlock()
        guard let handle else {
            call.reject("导入会话不存在或已结束")
            return
        }
        do {
            try handle.write(contentsOf: bytes)
            call.resolve(["written": bytes.count])
        } catch {
            call.reject("写入导入文件失败：\(error.localizedDescription)")
        }
    }

    /// 收尾：关闭句柄并回报最终路径与大小。
    @objc func finishBackupImport(_ call: CAPPluginCall) {
        guard let token = call.getString("token") else {
            call.reject("缺少 token")
            return
        }
        Self.importLock.lock()
        let handle = Self.importHandles.removeValue(forKey: token)
        let url = Self.importPaths.removeValue(forKey: token)
        Self.importLock.unlock()
        guard let handle, let url else {
            call.reject("导入会话不存在或已结束")
            return
        }
        do {
            try handle.close()
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
            call.resolve(["path": url.path, "size": size])
        } catch {
            call.reject("关闭导入文件失败：\(error.localizedDescription)")
        }
    }

    /// 恢复完（或失败）后删掉临时文件，别把带凭据的备份留在 tmp 里。
    @objc func discardBackupImport(_ call: CAPPluginCall) {
        if let path = call.getString("path") {
            try? FileManager.default.removeItem(atPath: path)
        }
        // resolve 的默认参数就是空字典，别写成 [:]（类型推断容易踩坑）
        call.resolve()
    }
}
