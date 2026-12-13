import Capacitor
import UIKit
import WebKit

/**
 把「本机网关地址」注入页面。

 ── 为什么要单独一个视图控制器 ──────────────────────────────
 手机端界面（`mobile/`）不知道自己连的是哪台网关：地址由用户在「服务器」页填。
 iOS 上多出第三种形态 —— 网关是链进本 App 的，绑在 127.0.0.1 的固定端口上，
 用户既不知道也不该填。原生侧把地址塞进 `window.__A2A_LOCAL_GATEWAY__`，
 界面的 `servers.ts: builtinServer()` 认这个全局，把它当成兜底服务器
 （用户自己配过就听用户的，见那里的注释）。

 ── 为什么要在 super 之前起网关 ────────────────────────────
 界面第一帧就会 `fetch /api/…`。等 WebView 起来再起网关，用户看到的是满屏
 「无法连接网关」。所以在 `super.viewDidLoad()`（Capacitor 在这里创建并加载
 WebView）之前同步把网关拉起来。

 ── 为什么要 reload 一次 ───────────────────────────────────
 用户脚本（`WKUserScript`）只能在 WebView 创建之后装，而那时首帧已经在
 加载了 —— 装完不重载，首帧的 JS 读不到全局变量。于是：先 `evaluateJavaScript`
 尽量赶上首帧（多数情况下赶得上，因为网关启动耗时远超 WebView 解析），
 再装 `documentStart` 脚本并 reload 一次兜底。重载发生在本地，代价是一次
 白屏闪烁，远小于「一屏错误提示」。

 ── 为什么继承 AppBridgeViewController 而不是 CAPBridgeViewController ──
 上游的 `Main.storyboard` 里那个控制器的 Custom Class 是
 `AppBridgeViewController`，它负责注册 ImageSaver 插件（见
 `ImageSaverPlugin.swift` 的 `capacitorDidLoad`）。直接继承
 `CAPBridgeViewController` 并顶替掉那个类名，会把插件注册一起弄丢 ——
 表现是「保存助手图片」悄悄失效。
 所以这里继承它、只加网关启动；`capacitorDidLoad` 调 super 保住
 ImageSaver 插件，再注册我们自己的 GatewaySettings（端口设置）。

 ── 怎么接进工程 ───────────────────────────────────────────
 CI 会 `sed` 掉 `Main.storyboard` 里的 `AppBridgeViewController` →
 `GatewayViewController`（见 .github/workflows/build-ios.yml）。
 手工接入时同样改这一处 Custom Class。
 */
final class GatewayViewController: AppBridgeViewController {

    // 注册端口设置插件：前端通过 GatewaySettings.setPort() 写端口文件
    override func capacitorDidLoad() {
        super.capacitorDidLoad()
        bridge?.registerPluginInstance(GatewaySettingsPlugin())
    }

    override func viewDidLoad() {
        // 回到前台时自愈：网关可能被系统在后台回收，界面却还活着
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil,
        )

        // ① 先把网关拉起来（阻塞约 1 秒，首次启动会开库、读配置、登记插件包）
        // 3.6 的插件是 wasm，不再随包内置 native 插件目录；
        // 这里只需要把网关拉起来（后端由 JIT 探测决定）。
        _ = GatewayBridge.shared.start()

        // ② 再让 Capacitor 创建并加载 WebView
        super.viewDidLoad()

        injectGatewayAddress()

        // ── 白屏诊断 ────────────────────────────────────────────
        // 有人反馈过「装好后一片白」。白屏可能是 HTML 根本没加载，也可能是
        // HTML 加载了但 JS 在首屏就抛错 —— 两者的修法完全不同，而现场只能
        // 靠日志区分。所以启动 4 秒后探一次文档状态：
        //   ready=loading + body=0  → 资源没加载进来
        //   ready=complete + body>0 → 文档正常，问题在 JS / 网关地址
        // 同时把注入的两个全局也带出来，能确认注入是否生效。
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self else { return }
            guard let webView = self.webView else {
                GatewayBridge.fileLog("WebView 诊断：webView 为 nil")
                return
            }
            let js = "JSON.stringify({ready:document.readyState,"
                + "body:(document.body?document.body.innerHTML.length:-1),"
                + "scripts:document.scripts.length,"
                + "gateway:(window.__A2A_LOCAL_GATEWAY__||''),"
                + "err:(window.__A2A_GATEWAY_ERROR__||'')})"
            webView.evaluateJavaScript(js) { result, error in
                let text = result.map { "\($0)" } ?? "nil"
                let reason = error?.localizedDescription ?? "none"
                GatewayBridge.fileLog(
                    "WebView 诊断：url=\(webView.url?.absoluteString ?? "nil") \(text) jsError=\(reason)",
                )
            }
        }
    }

    /// App 回到前台：网关不在跑就重启，并把新地址重新注入页面。
    ///
    /// 注入要在主线程做（WKWebView 的要求），而 `ensureRunning` 会阻塞
    /// 约 1 秒 —— 放在后台线程等它，完成后回主线程注入，避免卡住前台动画。
    @objc private func handleBecomeActive() {
        // 进程内网关在跑，或外部网关（独立进程 / launchd）还活着 —— 都不用管
        guard agent2api_ios_running() != 1, !GatewayBridge.shared.externalAlive else { return }
        let before = GatewayBridge.shared.baseURL
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let ok = GatewayBridge.shared.ensureRunning()
            let after = GatewayBridge.shared.baseURL
            DispatchQueue.main.async {
                guard let self else { return }
                if ok, after != before {
                    // 端口变了（旧端口被别的进程占了）：重新注入，否则页面还在打旧地址
                    self.injectGatewayAddress()
                } else if ok {
                    NSLog("[Gateway] 已自动重启（端口未变）")
                } else {
                    NSLog("[Gateway] 自动重启失败：\(GatewayBridge.shared.lastError ?? "未知")")
                }
            }
        }
    }

    private func injectGatewayAddress() {
        guard let webView else { return }

        // ── 起不来时：把原因也注进去 ────────────────────────────
        // 界面的 `builtinServer()` 会返回 nil，落到「网关没有启动」那一屏。
        // 但「没有启动」这四个字对排查毫无用处 —— 真正的原因（错误码 +
        // 文案）只有 Rust 知道。所以一并注入，让那一屏直接显示出来：
        // 用户截个图就够，不必去导日志。
        guard let base = GatewayBridge.shared.baseURL else {
            let reason = GatewayBridge.shared.lastError ?? "（Rust 没有给出原因）"
            let escaped = reason
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "'", with: "\\'")
                .replacingOccurrences(of: "\n", with: " ")
            let source = "window.__A2A_GATEWAY_ERROR__ = '\(escaped)';"
            webView.evaluateJavaScript(source, completionHandler: nil)
            let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
            webView.configuration.userContentController.addUserScript(script)
            NSLog("[Gateway] 未启动：\(reason)")
            return
        }

        let source = "window.__A2A_LOCAL_GATEWAY__ = '\(base)';"

        // 首帧：尽量在页面脚本执行前塞进去
        webView.evaluateJavaScript(source, completionHandler: nil)

        // 兜底：之后每次文档开始都注入（含 reload 与前进后退）
        let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        webView.configuration.userContentController.addUserScript(script)

        // 首帧多半已经跑过 JS 了，重载一次让 documentStart 脚本生效。
        // 只在还没拿到过地址时做一次，避免 reload 循环。
        if !didReload {
            didReload = true
            webView.reload()
        }
    }

    /// 只重载一次（见上）。
    private var didReload = false
}
