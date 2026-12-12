import AVFoundation
import Foundation
import UIKit

/**
 后台常驻：用「正在播放音频」把 App 钉在后台。

 ── 为什么需要它 ─────────────────────────────────────────────
 网关是**进程内**的本地 HTTP 服务（`agent2api_ios_start` 链在 App 里）。
 App 一退到后台，SpringBoard 很快把它挂起，监听套接字随之失效 ——
 面板和客户端立刻拿到 `ECONNREFUSED`。

 TrollStore 给的 entitlement 挡不住这件事：挂起由 SpringBoard /
 RunningBoard 依据 `UIBackgroundModes` 与 App 的实际运行状态决定，
 跟沙盒、`platform-application` 都无关。真正有效的只有「让系统认为你
 正在做一件被允许在后台持续进行的事」。

 `UIBackgroundModes = [audio]`（见 CI 里的 PlistBuddy 注入）+ 真的在
 播音频，就是这条路径。播**静音**是为了不打扰用户，同时避免被判定为
 「声明了音频模式却没在播」。

 ── 为什么用 AVAudioEngine 合成而不是循环一个音频文件 ────────
 · 不占存储，也不用往 bundle 里塞资源；
 · 合成零信号（全 0 buffer）比解码文件省 CPU；
 · 采样率取 8 kHz 单声道即可 —— 反正是静音，越小越省。

 ── 关于「会不会被划掉」────────────────────────────────────
 用户从多任务界面上滑杀掉 App，进程必然终止，这条也救不了；那是用户
 明确的意图，不该对抗。这里解决的是「正常退到后台被系统回收」。
 */
final class BackgroundKeeper {
    static let shared = BackgroundKeeper()

    private let engine = AVAudioEngine()
    private var player: AVAudioPlayerNode?
    private var running = false
    /// 系统事件观察者是否已注册（避免重复注册）
    private var observing = false
    /// 是否成功进入后台保活（日志里要能看到结论）
    private(set) var active = false
    private(set) var lastError: String?

    private init() {}

    /// 开始保活。幂等：重复调用只记一次日志。
    ///
    /// 调用时机是 App 启动完成后（`GatewayBridge.startNow` 成功启动网关之后）。
    /// 不放在 `didFinishLaunching` 是因为那时音频会话还没配好，容易被打断。
    func start() {
        if running { return }
        running = true

        let session = AVAudioSession.sharedInstance()
        do {
            // `.playback` + `.mixWithOthers`：不打断用户正在听的音乐/播客，
            // 也不抢「正在播放」的锁屏卡片（`setActive(true)` 仍然要，否则
            // 引擎起不来）。
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            lastError = "配置音频会话失败：\(error.localizedDescription)"
            GatewayBridge.fileLog("后台保活不可用（\(error.localizedDescription)）")
            running = false
            return
        }

        // 8 kHz 单声道：静音信号，越小越省
        let format = AVAudioFormat(standardFormatWithSampleRate: 8_000, channels: 1)
        guard let format else {
            lastError = "创建音频格式失败"
            GatewayBridge.fileLog("后台保活不可用（音频格式创建失败）")
            running = false
            return
        }

        let node = AVAudioPlayerNode()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0
        player = node

        do {
            try engine.start()
        } catch {
            lastError = "启动音频引擎失败：\(error.localizedDescription)"
            GatewayBridge.fileLog("后台保活不可用（\(error.localizedDescription)）")
            running = false
            return
        }

        // 每 0.5 秒排一个静音 buffer，并持续补排。
        // 不能只排一次：排完就停，系统会认为音频播放结束，照样挂起。
        scheduleSilence(format: format)
        node.play()
        active = true
        lastError = nil
        observeSystemEvents()
        GatewayBridge.fileLog("后台保活已开启（音频模式，静音 8 kHz）")
    }

    /// 监听系统事件，保住这条「正在播放」的状态。
    ///
    /// 两种会打断它的情况：
    ///   · 来电 / Siri / 其他 App 抢走音频会话（interruptionNotification）；
    ///   · 系统在后台把音频引擎停掉，回到前台时引擎已经不跑了。
    /// 都只做一件事：重新拉起。已经在跑就什么都不做（幂等）。
    private func observeSystemEvents() {
        guard !observing else { return }
        observing = true
        let center = NotificationCenter.default
        center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main,
        ) { [weak self] note in
            guard let self else { return }
            let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard let type = raw.flatMap(AVAudioSession.InterruptionType.init(rawValue:)) else { return }
            switch type {
            case .began:
                GatewayBridge.fileLog("后台保活：音频被系统打断（来电 / 其他 App）")
            case .ended:
                GatewayBridge.fileLog("后台保活：音频中断结束，重新拉起")
                self.resumeAfterInterruption()
            @unknown default:
                break
            }
        }
        center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main,
        ) { [weak self] _ in
            guard let self, self.running, !self.engine.isRunning else { return }
            GatewayBridge.fileLog("后台保活：回到前台，引擎已停，重新拉起")
            self.resumeAfterInterruption()
        }
    }

    /// 中断结束后恢复：重新激活会话并启动引擎，再继续排静音。
    private func resumeAfterInterruption() {
        guard running else { return }
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            if !engine.isRunning {
                try engine.start()
            }
            player?.play()
            active = true
            lastError = nil
        } catch {
            active = false
            lastError = error.localizedDescription
            GatewayBridge.fileLog("后台保活恢复失败：\(error.localizedDescription)")
        }
    }

    /// 停止保活（用户主动退出网关时用）。
    func stop() {
        guard running else { return }
        running = false
        active = false
        player?.stop()
        engine.stop()
        if let player {
            engine.detach(player)
        }
        player = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        GatewayBridge.fileLog("后台保活已关闭")
    }

    /// 排一段静音，并在播放完成回调里继续排 —— 形成不断流的零信号。
    private func scheduleSilence(format: AVAudioFormat) {
        guard running, let player else { return }
        let frames: AVAudioFrameCount = 4_000 // 8 kHz 下约 0.5 秒
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        // 全 0 = 静音。PCMBuffer 分配时就是 0，这里显式写一遍以防复用。
        if let channels = buffer.floatChannelData {
            for channel in 0..<Int(format.channelCount) {
                channels[channel].update(repeating: 0, count: Int(frames))
            }
        }
        player.scheduleBuffer(buffer) { [weak self] in
            // 回调在音频线程上，回到主线程再排下一段，避免与 stop() 竞争
            DispatchQueue.main.async {
                self?.scheduleSilence(format: format)
            }
        }
    }
}
