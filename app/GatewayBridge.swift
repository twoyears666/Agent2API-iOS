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
 首次启动实测 1~3 秒（开库 + 读配置 + 登记插件包），配一个启动图完全可接受；
 比让用户看到一屏错误好。

 ── 日志为什么放 Documents ─────────────────────────────────
 设备上没有 Xcode 控制台，`NSLog` 与 Rust 的 `eprintln!` 都进虚无。而
 「网关没起来」恰恰只发生在最早期，界面上只会显示一句「网关没有启动」。
 所以：

   · 日志写在 `Documents/Agent2API/gateway.log`；
   · Swift 这一侧写启动参数、每次端口尝试、错误码与文案；
   · Rust 那一侧（`[ios-host]` / `[Server]` / `[Plugin]`）写进**同一个文件**；
   · `Info.plist` 开了 `UIFileSharingEnabled`，于是「文件」App 里能直接看到
     「我的 iPhone → Agent2API」这个目录，把 gateway.log 拖出来就行。

 这样即使 Rust 在第一步就崩了，也能拿到「崩在哪一步、什么参数」。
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

    /// 本次启动实际要试的端口：用户保存过就优先，否则用默认序列。
    private static func candidatePorts() -> [UInt16] {
        var list: [UInt16] = []
        if let saved = GatewaySettingsPlugin.readPort() { list.append(saved) }
        for port in ports where !list.contains(port) { list.append(port) }
        return list
    }

    private(set) var port: UInt16 = 0
    private(set) var lastError: String?

    /// 网关基地址（`http://127.0.0.1:<port>`）；没起来时为 nil。
    var baseURL: String? {
        port == 0 ? nil : "http://127.0.0.1:\(port)"
    }

    // MARK: - 日志

    /// `Documents/Agent2API/gateway.log`
    ///
    /// 目录刻意与配置目录（Application Support）分开：Documents 会被 iCloud
    /// 备份、也会出现在「文件」App 里，把数据库放进去既没必要也不安全。
    /// 心跳：每 2 秒往日志写一行，证明**进程还活着**。
    ///
    /// ── 为什么需要 ─────────────────────────────────────────────
    /// 之前几次日志都是戛然而止，但分不清是「进程死了」还是
    /// 「某条任务卡住了」。心跳跑在独立的 DispatchQueue 上，
    /// 只要它还在跳，就说明进程活着、只是业务线程卡住；
    /// 心跳也停了，才是真的死了。
    private static var heartbeatTimer: DispatchSourceTimer?

    static func startHeartbeat() {
        guard heartbeatTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "agent2api.heartbeat"))
        timer.schedule(deadline: .now() + 2, repeating: 2)
        var count = 0
        timer.setEventHandler {
            count += 1
            fileLog("心跳 #\(count)")
        }
        timer.resume()
        heartbeatTimer = timer
    }

    /// 崩溃信号处理器：进程死之前把信号与出错地址写进日志。
    ///
    /// ── 为什么需要 ─────────────────────────────────────────────
    /// iOS 上 Rust 的 panic hook 只捕获 panic；SIGSEGV / SIGBUS / SIGILL
    /// 这类硬崩溃走的是信号路径，stderr 没有去处，日志里就什么都不剩
    /// （之前几次都是这样：日志停在某个 [Plugin] 行，之后整个进程消失）。
    ///
    /// 处理器里**只能用 async-signal-safe 的调用**：不 malloc、不拼字符串、
    /// 不用 NSLog。所以这里预先分配一块静态缓冲，手工写十六进制，
    /// 最后用 `write(2)` 落到日志文件。
    ///
    /// 写完把信号恢复默认再重新抛出，系统的 .ips 报告照常生成。
    private static var crashFd: Int32 = -1
    private static var crashAltStack: UnsafeMutableRawPointer?
    private static var crashBuffer = [UInt8](repeating: 0, count: 160)

    static func installCrashHandler() {
        // 已经装过就别再 open 一次：每 open 一次就多一个永不关闭的 fd，
        // 重复初始化会把 fd 慢慢耗光。
        if crashFd < 0 {
            crashFd = open(logURL().path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        }
        guard crashFd >= 0 else { return }

        // ── 备用信号栈 ────────────────────────────────────────────
        // 栈溢出引发的 SIGSEGV 里，处理器**必须**在另一条栈上运行才跑得起来：
        // 否则它一进来就再次踩到已经耗尽的主栈，直接二次 fault，系统只能
        // 用 SIGKILL 收场 —— 表现就是「日志戛然而止，连 [crash] 都没有」。
        // 之前几次崩溃正好是这个形态，所以要装上 sigaltstack。
        if crashAltStack == nil {
            let size = 64 * 1024
            let stack = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
            crashAltStack = stack
            var description = stack_t()
            description.ss_sp = stack
            description.ss_size = size
            description.ss_flags = 0
            sigaltstack(&description, nil)
        }

        for sig in [SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGFPE, SIGTRAP] {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { signo, info, _ in
                let address = info.map { UInt(bitPattern: $0.pointee.si_addr) } ?? 0
                GatewayBridge.noteCrash(signal: signo, address: address)
                signal(signo, SIG_DFL)
                raise(signo)
            }
            action.sa_flags = SA_SIGINFO | SA_ONSTACK
            sigaction(sig, &action, nil)
        }
    }

    // 预分配的字节表：信号处理器里**不能**调用 malloc / 拼字符串，
    // 所以这些字面量在类初始化时就转成 [UInt8]，处理时只做内存拷贝。
    private static let crashPrefix: [UInt8] = Array("\n[crash] signal=".utf8)
    private static let crashMiddle: [UInt8] = Array(" addr=0x".utf8)
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    /// 只做「格式化到静态缓冲 + write」这两件事。
    private static func noteCrash(signal signo: Int32, address: UInt) {
        var index = 0
        for byte in crashPrefix where index < crashBuffer.count {
            crashBuffer[index] = byte
            index += 1
        }
        if signo >= 10, index < crashBuffer.count {
            crashBuffer[index] = UInt8(48 + signo / 10)
            index += 1
        }
        if index < crashBuffer.count {
            crashBuffer[index] = UInt8(48 + signo % 10)
            index += 1
        }
        for byte in crashMiddle where index < crashBuffer.count {
            crashBuffer[index] = byte
            index += 1
        }
        var shift = 60
        while shift >= 0, index < crashBuffer.count {
            crashBuffer[index] = hexDigits[Int((address >> UInt(shift)) & 0xF)]
            index += 1
            shift -= 4
        }
        if index < crashBuffer.count {
            crashBuffer[index] = 10
            index += 1
        }
        _ = crashBuffer.withUnsafeBytes { raw in
            write(crashFd, raw.baseAddress, index)
        }
    }

    /// 启动自检：把内核真正授予的权限与 JIT 可用性打到日志里。
    ///
    /// ── 为什么需要 ─────────────────────────────────────────────
    /// 签名里写了哪些 entitlement，运行时读不到；而「内核实际放行了什么」
    /// 才是决定 wasm 后端能不能用的东西。装上插件崩过一次，日志显示
    /// wasm 编译、实例化、两次调用全部成功，之后进程消失 —— 需要证据
    /// 排除「执行 JIT 代码」这一环。
    ///
    /// 这里做四件事：
    ///   1. 用 csops 读本进程的代码签名标志位（是否被当作 platform binary、
    ///      是否允许调试、是否强制库校验……）
    ///   2. 问系统是否支持 JIT 写保护（pthread_jit_write_protect_supported_np）
    ///   3. 用 memorystatus_control 读/写本进程的 jetsam 内存上限
    ///      （entitlement 只是「允许你要」，不调用内核不会主动加额度）
    ///   4. 试 mmap RWX + 写入 + mprotect RX（之前的探测）
    ///   5. **真的调用**那段 JIT 代码 —— 这是决定性的一步。若这里崩，
    ///      日志最后一行会是「准备执行 JIT 代码」，直接证明执行环节不可用。
    static func logPrivilegeDiagnostics() {
        // ① 代码签名标志
        typealias CsopsFn = @convention(c) (Int32, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        if let handle = dlopen(nil, RTLD_NOW),
           let symbol = dlsym(handle, "csops") {
            let csops = unsafeBitCast(symbol, to: CsopsFn.self)
            var flags: UInt32 = 0
            // CS_OPS_STATUS = 0
            let rc = withUnsafeMutablePointer(to: &flags) { pointer in
                csops(getpid(), 0, UnsafeMutableRawPointer(pointer), MemoryLayout<UInt32>.size)
            }
            if rc == 0 {
                let known: [(UInt32, String)] = [
                    (0x0000_0001, "CS_VALID"),
                    (0x0000_0004, "CS_GET_TASK_ALLOW"),
                    (0x0000_0100, "CS_HARD"),
                    (0x0000_0200, "CS_KILL"),
                    (0x0000_0800, "CS_RESTRICT"),
                    (0x0001_0000, "CS_RUNTIME"),
                    (0x0008_0000, "CS_INSTALLER"),
                    (0x0020_0000, "CS_DYLD_PLATFORM"),
                    (0x0400_0000, "CS_PLATFORM_BINARY"),
                    (0x1000_0000, "CS_DEBUGGED"),
                ]
                let set = known.filter { flags & $0.0 != 0 }.map { $0.1 }.joined(separator: " ")
                fileLog("代码签名标志 0x\(String(flags, radix: 16)) [\(set)]")
            } else {
                fileLog("csops 读取失败 rc=\(rc) errno=\(errno)")
            }
        }

        // ①b jetsam 内存上限
        //
        // ── 为什么签名里有 entitlement 还要主动调 ──────────────────
        // `com.apple.developer.kernel.increased-memory-limit` 和
        // `com.apple.private.memorystatus` 在 XNU 里只负责**放行鉴权**：
        // kern_memorystatus.c 的 memorystatus_control() 先查
        // `kauth_cred_issuser() || IOCurrentTaskHasEntitlement(MEMORYSTATUS_ENTITLEMENT)`，
        // 过了这一关才去执行命令。也就是说 entitlement 只回答「准不准你动」，
        // 至于「把上限改成多少」必须自己发一次 syscall —— 不调用，内核就按
        // 机型默认值（iPad 上大约 2–3 GB）继续判，phys footprint 一冲高就被
        // jetsam SIGKILL。之前的崩溃现场出现过 `pmap_enter retried due to
        // resource shortage`，正是内存压力打满的表现。
        //
        // ── 单位（踩过一次的坑）──────────────────────────────────
        // 这条命令全程用 **MiB**：memorystatus_memlimit_properties_t 的字段
        // 注释写的是 “(in MB)”，task_set_phys_footprint_limit_internal()
        // 内部再 `new_limit_mb << 20` 转字节。所以这里传 6144 表示 6 GiB，
        // **不是**字节数 —— 传字节数会得到一个天文数字，等于没设。
        //
        // ── 失败不影响启动 ──────────────────────────────────────
        // 普通侧载 ipa 没有 entitlement，这里必然 EPERM；只记日志，继续跑。
        typealias MemorystatusFn = @convention(c) (UInt32, Int32, UInt32, UnsafeMutableRawPointer?, Int) -> Int32
        // MEMORYSTATUS_CMD_SET_JETSAM_TASK_LIMIT = 6（硬上限，超了 SIGKILL）
        // MEMORYSTATUS_CMD_GET_MEMLIMIT_PROPERTIES = 8
        let cmdSetTaskLimit: UInt32 = 6
        let cmdGetMemlimit: UInt32 = 8
        // 与 XNU 的 memorystatus_memlimit_properties_t 一一对应，共 16 字节
        struct MemlimitProperties {
            var active: Int32 = 0
            var activeAttr: UInt32 = 0
            var inactive: Int32 = 0
            var inactiveAttr: UInt32 = 0
        }
        if let handle = dlopen(nil, RTLD_NOW),
           let symbol = dlsym(handle, "memorystatus_control") {
            let memorystatus = unsafeBitCast(symbol, to: MemorystatusFn.self)
            let pid = getpid()

            // 读现状（默认值），这样日志里能对比出到底有没有真的抬上去
            var before = MemlimitProperties()
            let readRc = withUnsafeMutablePointer(to: &before) { pointer in
                memorystatus(cmdGetMemlimit, pid, 0,
                             UnsafeMutableRawPointer(pointer),
                             MemoryLayout<MemlimitProperties>.size)
            }
            if readRc == 0 {
                fileLog("内存上限（改前）active=\(before.active) MiB inactive=\(before.inactive) MiB")
            } else {
                fileLog("内存上限读取失败 rc=\(readRc) errno=\(errno)")
            }

            // 目标：物理内存的 3/4，按机型自动缩放。
            // iPad14,6（8 GB）→ 6144 MiB；4 GB 机型 → 3072 MiB。
            // 不要写固定下限 4096：在 4 GB 机器上那等于整机内存，
            // 顶到上限时会把 SpringBoard 一起拖进 jetsam 风暴，
            // 比维持系统默认上限还糟。3/4 本身已经给内核和其他 App
            // 留了 1/4 的活路，这也是 XNU 自己给前台 App 的量级。
            let physicalMib = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
            let target = max(512, physicalMib * 3 / 4)

            // ── 只升不降 ────────────────────────────────────────────
            // 这条命令是**覆盖**语义，不是「取较大值」。实测踩过：
            // 改前读到的 active 已经是 8192 MiB（`increased-memory-limit`
            // 那组 entitlement 已经把上限顶上去了），而我们按 3/4 算出
            // 5631 MiB 直接写进去 —— 回读确认 8192 → 5631，
            // 等于我们亲手把天花板**砍低了 2561 MiB**，然后才去装插件。
            // 所以先比一下，只有当目标确实更高时才发这条命令。
            if readRc == 0, before.active > 0, Int(before.active) >= target {
                fileLog("内存上限保持不变：当前 \(before.active) MiB 已不低于目标 \(target) MiB（物理内存 \(physicalMib) MiB）")
            } else {
                let setRc = memorystatus(cmdSetTaskLimit, pid, UInt32(target), nil, 0)
                if setRc == 0 {
                    fileLog("内存上限已提升到 \(target) MiB（物理内存 \(physicalMib) MiB）")
                } else {
                    fileLog("内存上限提升失败 rc=\(setRc) errno=\(errno)（目标 \(target) MiB）")
                }
            }

            // 回读验证：只有这里读到新值才算真的生效
            var after = MemlimitProperties()
            let verifyRc = withUnsafeMutablePointer(to: &after) { pointer in
                memorystatus(cmdGetMemlimit, pid, 0,
                             UnsafeMutableRawPointer(pointer),
                             MemoryLayout<MemlimitProperties>.size)
            }
            if verifyRc == 0 {
                fileLog("内存上限（改后）active=\(after.active) MiB inactive=\(after.inactive) MiB")
            } else {
                fileLog("内存上限回读失败 rc=\(verifyRc) errno=\(errno)")
            }
        } else {
            fileLog("memorystatus_control 不可用（拿不到符号）")
        }

        // ② JIT 写保护支持（Apple Silicon 上 JIT 的配套机制）
        typealias SupportedFn = @convention(c) () -> Int32
        if let handle = dlopen(nil, RTLD_NOW),
           let symbol = dlsym(handle, "pthread_jit_write_protect_supported_np") {
            let supported = unsafeBitCast(symbol, to: SupportedFn.self)()
            fileLog("JIT 写保护支持 \(supported == 1 ? "是" : "否")")
        } else {
            fileLog("JIT 写保护 API 不可用")
        }

        // ③④ 映射 + 执行
        let size = Int(getpagesize())
        let raw = mmap(nil, size, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        guard raw != MAP_FAILED else {
            fileLog("JIT 自检：mmap RWX 被拒 errno=\(errno)")
            return
        }
        defer { munmap(raw, size) }

        // arm64: mov w0, #42 ; ret  →  0x52800540, 0xD65F03C0
        let code = raw!.assumingMemoryBound(to: UInt32.self)
        code[0] = 0x5280_0540
        code[1] = 0xD65F_03C0

        if mprotect(raw, size, PROT_READ | PROT_EXEC) != 0 {
            fileLog("JIT 自检：mprotect RX 被拒 errno=\(errno)")
            return
        }

        fileLog("JIT 自检：准备执行 JIT 代码（若日志在此中断，说明执行环节崩溃）")
        typealias CodeFn = @convention(c) () -> Int32
        let fn = unsafeBitCast(raw!, to: CodeFn.self)
        let value = fn()
        fileLog("JIT 自检：执行成功，返回值 \(value)（期望 42）")
    }

    /// 探测本进程有没有 JIT 能力，返回该用的 wasm 后端。
    ///
    /// ── 为什么用 mmap 探测而不是看 entitlements ────────────────
    /// 签名里带了什么权限，运行时读不到（没有公开 API）。但「能不能拿到
    /// 可执行内存」可以直接试 —— 这正是 JIT 的唯一硬前提。
    ///
    /// ── 探测要覆盖完整的三步 ──────────────────────────────────
    /// 只试 `mmap(PROT_EXEC)` 不够：有些配置允许映射但禁止把它转成可执行。
    /// 所以走一遍 JIT 真正要做的事：
    ///   ① mmap 一块 RWX 匿名页
    ///   ② 往里写一条 arm64 指令（`ret`）
    ///   ③ mprotect 成 RX（W^X 转换）
    /// 三步都成功才算有 JIT。**不执行**那段代码 —— 万一平台骗人，
    /// 执行会直接段错误闪退，而探测失败只该导致「退到解释器」。
    ///
    /// 关掉沙盒（TrollStore 的 `no-sandbox` + `platform-application`）之后
    /// 这三步都会放行；普通侧载 ipa 在 ① 就被拒。
    private static func wasmStrategy() -> String? {
        let size = Int(getpagesize())
        let ptr = mmap(nil, size, PROT_READ | PROT_WRITE | PROT_EXEC,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0)
        guard ptr != MAP_FAILED else {
            fileLog("JIT 不可用（mmap RWX 被拒 errno=\(errno)），wasm 走解释器")
            return "pulley"
        }
        defer { munmap(ptr, size) }

        // ② 写一条 arm64 的 `ret`（0xD65F03C0），确认这块内存真的可写
        ptr!.assumingMemoryBound(to: UInt32.self).pointee = 0xD65F03C0

        // ③ 转成 RX，确认 W^X 转换被允许
        if mprotect(ptr, size, PROT_READ | PROT_EXEC) != 0 {
            fileLog("JIT 不可用（mprotect RX 被拒 errno=\(errno)），wasm 走解释器")
            return "pulley"
        }

        // TrollStore / 越狱已经放行可执行内存（no-sandbox + platform-application），
        // 探测三项全过就用 cranelift 原生编译。空 wasm 测试也通过。
        // 如果加载真实插件崩溃，现在网关侧每一步都写了日志，能定位到哪一步。
        // 用户可在设置里显式关闭 JIT 退回 pulley 解释器做对照。
        let jitDisabled = UserDefaults.standard.bool(forKey: "agent2api.wasm.nojit")
        if jitDisabled {
            fileLog("用户已关闭 JIT，wasm 走 pulley 解释器")
            return "pulley"
        }
        fileLog("JIT 可用，wasm 走 cranelift 原生编译（崩溃时看 gateway.log）")
        return "cranelift"
    }

    static func logURL() -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("Agent2API", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("gateway.log")
    }

    /// 往同一个日志文件追加一行 Swift 侧记录。
    ///
    /// 用 `FileHandle` 追加而不是 `write(to:)`：后者会整份覆盖，
    /// 而 Rust 那边正在往同一个文件里写。
    static func fileLog(_ message: String) {
        NSLog("[Gateway] \(message)")
        let url = logURL()
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let line = "[swift] \(formatter.string(from: Date())) \(message)\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            // 文件还不存在：第一次写就是这里建的。
            try? data.write(to: url, options: .atomic)
        }
    }

    // MARK: - 生命周期

    /// 起网关。幂等：已经在跑就直接返回。
    @discardableResult
    func start() -> Bool {
        if agent2api_ios_running() == 1, port != 0 { return true }
        // ── 外部网关（独立进程 / launchd）也要认 ──────────────────
        // `agent2api_ios_running()` 是**进程内**网关的标志。采用外部网关时
        // 我们从未调用 agent2api_ios_start，它永远是 0 —— 不特判就会把
        // 「已经在服务」误判成「没起来」，然后反复整轮重新初始化。
        if externalAlive { return true }
        // ── 为什么另起一条线程 ──────────────────────────────────
        // iOS 主线程的栈只有 1 MB（macOS 是 8 MB）。`ServerState::bootstrap`
        // 那一串调用里，配置快照、serde 反序列化、SQLite 的 C 栈帧叠起来不小，
        // 在主线程上跑有栈溢出风险 —— 而栈溢出的表现是**进程直接没了**，
        // 日志最多留下开头那一行，正是最难查的形态。
        // 起一条 8 MB 栈的线程，顺便把「阻塞主线程」这件事也挡在外面。
        return Self.onLargeStack { self.startNow() }
    }

    /// 确保网关在跑：**被杀过就重启**，不需要杀掉 App。
    ///
    /// ── 为什么需要这个 ────────────────────────────────────────
    /// iOS 会在内存压力下杀掉后台进程里的线程，Rust 侧的 axum 监听随之消失；
    /// 而 WebView 还活着，界面看起来正常，所有请求却开始失败。
    /// 用户切回前台（或重新打开 App）时应当自愈，而不是要求杀 App 重开。
    ///
    /// 端口沿用上次的：进程死了端口就空出来了，绑定同一个端口后
    /// WebView 里注入的 `__A2A_LOCAL_GATEWAY__` 依然有效。
    @discardableResult
    func ensureRunning() -> Bool {
        if agent2api_ios_running() == 1 { return true }
        // 外部网关还活着就什么都不用做（见 start() 的说明）
        if externalAlive { return true }
        Self.fileLog("检测到网关未运行，自动重启")
        port = 0
        return start()
    }

    /// 当前用的是「外部网关」（独立进程或 launchd 托管）且它还活着。
    ///
    /// 判据是**端口真的有应答**，不是记一个布尔值 —— 外部进程可能被系统
    /// 杀掉，那种情况下要允许回退到进程内模式。
    var externalAlive: Bool {
        guard GatewayDaemon.shared.adoptedExternal, port != 0 else { return false }
        return GatewayDaemon.shared.probeExisting(port: Int(port))
    }

    /// 在一条 8 MB 栈的独立线程上跑，等它结束。
    ///
    /// 调用方（`viewDidLoad`）确实要等 —— 界面第一帧就要 fetch，网关没起来
    /// 就是一屏错误。但等的是**另一条线程**，主线程只是挂起，不占 Rust 的栈。
    private static func onLargeStack(_ body: @escaping () -> Bool) -> Bool {
        let done = DispatchSemaphore(value: 0)
        // 用 class 装箱，避免闭包捕获 var 的并发告警
        final class Box { var value = false }
        let box = Box()
        let thread = Thread {
            box.value = body()
            done.signal()
        }
        thread.stackSize = 8 * 1024 * 1024
        thread.name = "agent2api-gateway-start"
        thread.start()
        done.wait()
        return box.value
    }

    /// `start` 的本体（在 8 MB 栈的线程上执行）。
    /// 是否已经完整跑过一次初始化。
    ///
    /// `didBecomeActiveNotification` 在 viewDidLoad 之后紧接着就会触发，
    /// 而那时外部网关刚被采用、`agent2api_ios_running()` 仍是 0 —— 没有这道
    /// 闸就会立刻再跑一遍完整初始化（重复 open 日志 fd、重复探测、重复
    /// 打印一整套「App 启动」）。日志里那种 70 秒内五次「App 启动」就是它。
    private var initialized = false

    private func startNow() -> Bool {
        if initialized { return true }

        let bundle = Bundle.main
        let version = (bundle.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
        let build = (bundle.infoDictionary?["CFBundleVersion"] as? String) ?? "?"
        Self.fileLog("── App 启动 ── v\(version) (\(build)) \(UIDeviceInfo.summary)")

        // ── 配置目录 ────────────────────────────────────────────
        // 必须是沙盒内的可写路径。`Library/Application Support` 不会被
        // 「系统清理缓存」删掉，也不会被 iCloud 备份撑大（数据库和日志都在
        // 这里，备份体积会很难看）。
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let home = support.appendingPathComponent("Agent2API", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        } catch {
            lastError = "建配置目录失败：\(error.localizedDescription)"
            Self.fileLog("❌ \(lastError ?? "")")
            return false
        }

        // ── 设备身份交给网关 ────────────────────────────────────
        // iOS 上没有 `sw_vers`/`uname -a` 可跑，而网关的「系统信息」要显示
        // 机型与系统版本。用环境变量把这两项带进去，Rust 侧在
        // `system_info::os_version()` 里读（见那里的 iOS 分支）。
        // 必须在 `agent2api_ios_start` **之前**设好：bootstrap 会读它。
        setenv("AGENT2API_DEVICE_MODEL", UIDeviceInfo.machine, 1)
        setenv("AGENT2API_OS_VERSION", UIDeviceInfo.systemVersion, 1)

        let logPath = Self.logURL().path
        // 先把权限与 JIT 自检写进日志，再决定后端
        Self.installCrashHandler()
        Self.startHeartbeat()
        Self.logPrivilegeDiagnostics()
        let strategy = Self.wasmStrategy()
        Self.fileLog("配置目录 \(home.path)")
        Self.fileLog("日志文件 \(logPath)")
        Self.fileLog("wasm 后端 \(strategy ?? "默认（cranelift）")")
        Self.fileLog("候选端口 \(Self.candidatePorts().map(String.init).joined(separator: ", "))")

        // ── 先看有没有独立网关在跑 ──────────────────────────────
        // 两种来源：launchd 托管的 daemon（.deb 装的越狱环境），或上一次
        // 由 App 自己 spawn 出去的游离进程。命中就直接采用，绝不重复启动 ——
        // 否则两个实例抢同一个数据库。
        let daemon = GatewayDaemon.shared
        if daemon.launchdManaged {
            Self.fileLog("检测到 launchd 托管的网关（\(GatewayDaemon.sharedHome)）")
        }
        for candidate in Self.candidatePorts() where daemon.probeExisting(port: Int(candidate)) {
            port = candidate
            lastError = nil
            daemon.adoptedExternal = true
            Self.fileLog("✅ 采用已在运行的网关 127.0.0.1:\(candidate)（本进程只做界面）")
            initialized = true
            // 外部网关不依赖本进程存活，不需要音频保活，开着只是白耗电
            BackgroundKeeper.shared.stop()
            return true
        }

        // ── 试着拉起独立进程 ────────────────────────────────────
        // 有 bundle 内二进制就能拉。失败（无越狱 / 无权限）就回退进程内。
        //
        // 小内存设备（< 4 GB）不拉：多一个常驻进程会把 WebKit 的渲染进程
        // 推到 jetsam 边缘，页面白屏但 App 还活着 —— 那种形态极难排查。
        // 这类设备走进程内 + 音频后台保活，后台常驻同样成立。
        if !daemon.daemonWorthSpawning {
            let physicalMib = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
            Self.fileLog("内存 \(physicalMib) MiB < 4096，不起独立进程（改用进程内 + 音频保活）")
        }
        for candidate in Self.candidatePorts() where daemon.daemonWorthSpawning {
            if let pid = daemon.spawnDetached(port: Int(candidate)) {
                Self.fileLog("已拉起独立网关进程 pid=\(pid) 端口=\(candidate)，等待就绪…")
                if daemon.waitUntilReady(port: Int(candidate)) {
                    port = candidate
                    lastError = nil
                    daemon.adoptedExternal = true
                    Self.fileLog("✅ 独立网关就绪 127.0.0.1:\(candidate)")
                    initialized = true
                    // 独立进程不受 App 生命周期影响，不需要音频保活
                    BackgroundKeeper.shared.stop()
                    return true
                }
                Self.fileLog("⚠️ 独立进程起来了但没就绪，改回进程内模式")
            }
        }
        if let error = daemon.lastError {
            Self.fileLog("独立网关不可用：\(error)")
        }

        // ── 回退：进程内模式（纯 TrollStore / 无越狱）──────────────
        // 这时网关与 App 同生共死，靠音频后台模式尽量续命。
        for candidate in Self.candidatePorts() {
            let code = home.path.withCString { homePtr in
                logPath.withCString { logPtr in
                    if let strategy {
                        return strategy.withCString { strategyPtr in
                            agent2api_ios_start(homePtr, logPtr, strategyPtr, candidate)
                        }
                    }
                    return agent2api_ios_start(homePtr, logPtr, nil, candidate)
                }
            }
            if code == 0 {
                port = candidate
                lastError = nil
                Self.fileLog("✅ 网关已启动（进程内）127.0.0.1:\(candidate)")
                initialized = true
                // 网关起来了才开后台保活：它靠「正在播放音频」把进程钉在后台，
                // 没有网关可保活时开着只是白耗电。
                BackgroundKeeper.shared.start()
                return true
            }

            let reason = Self.readLastError() ?? "（Rust 没有给出原因）"
            Self.fileLog("❌ 端口 \(candidate) 启动失败 code=\(code)：\(reason)")
            lastError = reason

            // -4 = 端口被占：换下一个候选。其余错误换端口也没用，直接收工。
            if code != -4 { break }
        }

        Self.fileLog("网关最终没有起来：\(lastError ?? "未知")")
        return false
    }

    /// 停网关。App 被系统回收前调用；正常退到后台不必停（后台任务要继续跑）。
    func stop() {
        Self.fileLog("请求停止网关")
        _ = agent2api_ios_stop()
        port = 0
    }

    private static func readLastError() -> String? {
        guard let raw = agent2api_ios_last_error() else { return nil }
        return String(cString: raw)
    }
}

/// 设备与系统版本：日志里带上，排查时能区分「某台机器」还是「某个系统版本」。
private enum UIDeviceInfo {
    /// 机型标识（`hw.machine`，例如 `iPad14,6`）。
    /// 不引 UIKit 的 UIDevice 也能拿到：sysctl 的 hw.machine。
    static var machine: String {
        var systemInfo = utsname()
        uname(&systemInfo)
        return withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// 系统版本（`16.1.1 (20B101)` 这种）。
    static var systemVersion: String {
        ProcessInfo.processInfo.operatingSystemVersionString
            .replacingOccurrences(of: "Version ", with: "")
    }

    static var summary: String {
        "\(machine) iOS \(systemVersion)"
    }
}
