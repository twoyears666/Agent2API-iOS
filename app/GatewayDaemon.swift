import Foundation

/**
 把网关从「App 进程内的静态库」改成「独立守护进程」。

 ── 为什么要独立进程 ─────────────────────────────────────────
 网关是本地 HTTP 服务。链在 App 里时，App 一被挂起监听就没了；用户上滑
 杀掉 App 更是直接断服。做成独立进程之后，App 退化成纯界面：它只是连
 `127.0.0.1:3066`，自己被杀掉重开都不影响服务。

 ── 三种形态，按可用性从优到劣 ──────────────────────────────
 1. **launchd 托管**（`.deb` 装的越狱环境）：plist 在
    `/var/jb/Library/LaunchDaemons/com.agent2api.gateway.plist`，开机自启、
    崩溃自动重拉。App 什么都不用做，探测到端口已被占用就直接用。
 2. **App 拉起的游离进程**（`.tipa` + 越狱设备）：把 bundle 里的
    `agent2api-gateway` 以 `setsid` 方式 spawn 成独立进程。它脱离 App 的
    会话，App 被杀后会被 launchd 收养，继续跑。
 3. **进程内**（纯 TrollStore、无越狱）：退回原来的 C ABI 进程内模式，
    配合 `BackgroundKeeper` 的音频后台模式尽量续命。

 ── 数据目录 ────────────────────────────────────────────────
 独立进程不能写在 App 容器里 —— 容器 UUID 每次重装都变，进程重启后找不到
 同一份数据。所以统一用 `/var/mobile/Library/Agent2API`：App 有
 `no-sandbox` 权限，能读写这个共享目录；daemon 以 mobile 身份跑，也归它。
 */
final class GatewayDaemon {
    static let shared = GatewayDaemon()

    /// 共享数据目录（独立进程与 App 共用）
    static let sharedHome = "/var/mobile/Library/Agent2API"
    /// 守护进程二进制在 App bundle 内的名字
    private static let binaryName = "agent2api-gateway"
    /// launchd 的 plist 路径（越狱环境才有）
    private static let launchdPlist = "/var/jb/Library/LaunchDaemons/com.agent2api.gateway.plist"

    /// 本次由 App 拉起的子进程 pid（0 表示没拉起过）
    private(set) var spawnedPid: pid_t = 0
    /// 是否采用了「外部已有网关」。
    ///
    /// 这个标记由 GatewayBridge 在采用外部网关时置位（它才是决定走哪条
    /// 启动路径的地方），所以 setter 不能收成 private。
    var adoptedExternal = false
    private(set) var lastError: String?

    private init() {}

    /// 这台设备适不适合再起一个独立进程。
    ///
    /// ── 为什么需要这道闸 ────────────────────────────────────────
    /// 独立进程意味着**两个**常驻进程：App（含 WKWebView）和 daemon
    /// （含 wasmtime）。iOS 的 WebKit 渲染进程还是第三个进程。
    ///
    /// 3 GB 机型（iPhone X 可用约 2824 MiB）上，这个组合会把内存推到
    /// jetsam 边缘：**WebContent 进程被回收时 App 自己还活着**，表现就是
    /// 「心跳正常、页面一片白」。实测反馈里的白屏正是这种形态。
    ///
    /// 所以小内存设备不上独立进程，退回「进程内网关 + 音频后台保活」——
    /// 只有一个进程，后台常驻依然成立（靠 UIBackgroundModes=audio）。
    /// 4 GB 及以上再启用 daemon。
    ///
    /// 注意：deb 由 launchd 托管的形态不受这里限制 —— 那种情况下 App
    /// 本来就不起进程内网关，总进程数没有增加。
    var daemonWorthSpawning: Bool {
        let physicalMib = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        return physicalMib >= 4096
    }

    /// bundle 里的守护进程二进制路径。
    ///
    /// 二进制由 package.sh 放在 .app 根目录（与主可执行文件同级），不是
    /// Resources 子目录。iOS 上 Bundle.main.resourcePath 就是 .app 本身，
    /// 所以 path(forResource:) 通常能找到；但为稳妥再直接拼一次 bundlePath
    /// —— 某些打包方式会把资源路径挪到别处。
    private var bundledBinary: String? {
        let manager = FileManager.default
        var candidates: [String] = []
        if let path = Bundle.main.path(forResource: Self.binaryName, ofType: nil) {
            candidates.append(path)
        }
        candidates.append(Bundle.main.bundlePath + "/" + Self.binaryName)
        for path in candidates where manager.isExecutableFile(atPath: path) {
            return path
        }
        return nil
    }

    /// 共享数据目录是否可用（不存在就尝试建），必要时把容器里的数据搬过来。
    ///
    /// ── 为什么要迁移 ────────────────────────────────────────────
    /// 以前网关跑在 App 里，数据库在容器目录
    /// （`Library/Application Support/Agent2API`）。独立进程不能写容器
    /// —— 容器 UUID 每次重装都变。所以统一到 `/var/mobile/Library/Agent2API`。
    ///
    /// 首次切换时共享目录是空的，而网关有安全闸门：没有管理员账号也没有
    /// API Key 就拒绝启动。空库必然被拒 → KeepAlive 每 10 秒重试一次，
    /// 永远起不来。所以这里做一次性搬迁：共享目录没有 agent2api.db 时，
    /// 把容器里的整份数据拷过去（账号、配置、API Key 都在里面）。
    ///
    /// 只搬一次：一旦共享目录里有库，就再也不会覆盖 —— 避免把用户后来在
    /// daemon 里改的数据冲掉。
    func prepareSharedHome() -> String? {
        let manager = FileManager.default
        do {
            try manager.createDirectory(
                atPath: Self.sharedHome,
                withIntermediateDirectories: true,
            )
            // 简单探活：真的能写才算可用
            let probe = Self.sharedHome + "/.write-probe"
            try "ok".write(toFile: probe, atomically: true, encoding: .utf8)
            try? manager.removeItem(atPath: probe)
        } catch {
            lastError = "共享目录不可用：\(error.localizedDescription)"
            return nil
        }

        migrateContainerDataIfNeeded()
        return Self.sharedHome
    }

    /// 容器 → 共享目录的一次性搬迁。失败只记日志，不阻断启动。
    private func migrateContainerDataIfNeeded() {
        let manager = FileManager.default
        let target = Self.sharedHome + "/agent2api.db"
        if manager.fileExists(atPath: target) {
            return // 已经搬过，或用户一直在用共享目录
        }
        // 容器目录：Documents 的上一级就是容器根，但更可靠的是直接问
        // Application Support（与 GatewayBridge 用的是同一个）。
        let support = manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let source = support.appendingPathComponent("Agent2API", isDirectory: true).path
        var isDir: ObjCBool = false
        guard manager.fileExists(atPath: source, isDirectory: &isDir), isDir.boolValue else {
            return // 全新安装，没有可搬的数据
        }
        guard manager.fileExists(atPath: source + "/agent2api.db") else {
            return
        }
        do {
            for name in try manager.contentsOfDirectory(atPath: source) {
                let from = source + "/" + name
                let to = Self.sharedHome + "/" + name
                if manager.fileExists(atPath: to) { continue }
                try manager.copyItem(atPath: from, toPath: to)
            }
            GatewayBridge.fileLog("已把容器数据迁移到共享目录 \(Self.sharedHome)")
        } catch {
            lastError = "迁移数据失败：\(error.localizedDescription)"
            GatewayBridge.fileLog("⚠️ 容器数据迁移失败：\(error.localizedDescription)")
        }
    }

    /// 端口上是否已经有 Agent2API 在服务。
    ///
    /// 判据用 `/api/session`：它总是返回 JSON（未登录时是 401 + JSON），
    /// 而随便一个别的服务不会长这样。只连回环、超时 1 秒，不拖慢启动。
    func probeExisting(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/session") else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = 1
        let semaphore = DispatchSemaphore(value: 0)
        var alive = false
        let task = URLSession.shared.dataTask(with: request) { data, response, _ in
            defer { semaphore.signal() }
            guard let http = response as? HTTPURLResponse else { return }
            // 401 / 200 都算：说明是网关在应答
            guard http.statusCode == 200 || http.statusCode == 401 else { return }
            guard let data, !data.isEmpty else { return }
            // 网关的 JSON 一定有 error 或 data 字段
            alive = true
        }
        task.resume()
        _ = semaphore.wait(timeout: .now() + 2)
        return alive
    }

    /// 拉起游离的守护进程。
    ///
    /// `setsid` 是这里的关键：它让子进程脱离 App 的会话与进程组，App 被
    /// 杀掉时不会连带收到信号。子进程随后被 launchd 收养，继续提供服务。
    ///
    /// 失败返回 nil，调用方据此回退到进程内模式。
    func spawnDetached(port: Int) -> pid_t? {
        guard let binary = bundledBinary else {
            lastError = "bundle 里没有 \(Self.binaryName)"
            return nil
        }
        guard let home = prepareSharedHome() else { return nil }

        var argv: [String] = [binary]
        argv.withUnsafeCStringArray { argvPtr in
            var env = ProcessInfo.processInfo.environment
            env["AGENT2API_PROXY_HOME"] = home
            env["AGENT2API_HOST"] = "127.0.0.1"
            env["AGENT2API_PROXY_PORT"] = String(port)
            env["AGENT2API_LOG_FILE"] = home + "/gateway-daemon.log"
            // daemon 拿不到 App 的 JIT 探测结果，直接指定原生后端；
            // 签名里有 platform-application，可执行内存会被放行。
            env["AGENT2API_WASM_STRATEGY"] = "cranelift"

            var envStrings: [String] = env.map { "\($0.key)=\($0.value)" }
            envStrings.withUnsafeMutableCStringArray { envPtr in
                var fileActions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&fileActions)
                // 输出重定向到日志文件：daemon 的 stdout 没人接，丢了就查不到问题
                let logPath = home + "/gateway-daemon.log"
                posix_spawn_file_actions_addopen(
                    &fileActions, 1, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644,
                )
                posix_spawn_file_actions_addopen(
                    &fileActions, 2, logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644,
                )

                // POSIX_SPAWN_SETSID：脱离会话，App 被杀不影响它
                var attr: posix_spawnattr_t?
                posix_spawnattr_init(&attr)
                posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

                var pid: pid_t = 0
                let rc = posix_spawn(&pid, binary, &fileActions, &attr, argvPtr, envPtr)
                posix_spawn_file_actions_destroy(&fileActions)
                posix_spawnattr_destroy(&attr)
                if rc == 0 {
                    spawnedPid = pid
                } else {
                    lastError = "posix_spawn 失败 rc=\(rc) errno=\(errno)"
                }
            }
        }
        return spawnedPid == 0 ? nil : spawnedPid
    }

    /// launchd 是否已经托管了网关（越狱环境）
    var launchdManaged: Bool {
        FileManager.default.fileExists(atPath: Self.launchdPlist)
    }

    /// 等端口真的能应答（daemon 起来要几百毫秒）。
    func waitUntilReady(port: Int, timeout: TimeInterval = 8) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if probeExisting(port: port) { return true }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return false
    }
}

// MARK: - 小工具：把 [String] 转成 C 字符串数组

private extension Array where Element == String {
    func withUnsafeCStringArray<T>(_ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T) -> T {
        var pointers: [UnsafeMutablePointer<CChar>?] = map { strdup($0) }
        pointers.append(nil)
        // free 收的是 UnsafeMutableRawPointer，这里显式转一次；
        // 空指针（数组末尾的 nil）跳过。
        defer {
            for pointer in pointers {
                if let pointer { free(UnsafeMutableRawPointer(pointer)) }
            }
        }
        return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
    }

    func withUnsafeMutableCStringArray<T>(
        _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> T,
    ) -> T {
        withUnsafeCStringArray(body)
    }
}
