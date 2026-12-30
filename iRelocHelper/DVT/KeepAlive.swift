import AVFAudio
import Foundation

/// 静音音频保活。
///
/// 软件定位模拟靠一条一直开着的连接维持：本 App 一被系统挂起，
/// 连接就断，手机立刻回到真实定位。所以模拟期间放一段几乎听不见的
/// 20Hz 低音（音量极低，人耳听不到），iOS 会把本 App 当成正在放声音
/// 的应用，不轻易挂起它。`.mixWithOthers` 表示不打断用户正在听的
/// 音乐/播客。
///
/// 照 AltLoad（mirazbakis/AltLoad）的 KeepAlive 静音音频部分改写
/// （只取音频保活，不取它的后台定位保活——本 App 已有 LocationMonitor
/// 在跑定位监测）。
/// Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
///
/// 前提：Info.plist 的 UIBackgroundModes 要包含 `audio`，
/// 否则切到后台音频会被系统停掉，保活失效。
@MainActor
final class KeepAlive {
    static let shared = KeepAlive()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private var audioRunning = false
    /// 用户（调用方）想要保活开着，哪怕此刻被来电等打断了也要找机会恢复。
    private var audioWanted = false
    private var observers: [NSObjectProtocol] = []

    /// 当前是不是真的在放（给状态文案/诊断用，不假装）。
    var isRunning: Bool { audioRunning && engine.isRunning && player.isPlaying }

    init() {}

    // MARK: - 启停

    /// 开始静音保活。重复调用无副作用。
    func start() {
        audioWanted = true
        watchForStops()
        guard !audioRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            // .playback：后台也能继续放；.mixWithOthers：不抢用户的音乐。
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])

            // 格式必须在 session 激活之后、从混音器输出端取，
            // 否则采样率可能是 0，缓冲区建不出来、什么都不放
            // （AltLoad 踩过的坑，照它的修法）。
            if player.engine == nil { engine.attach(player) }
            let format = engine.mainMixerNode.outputFormat(forBus: 0)
            guard format.sampleRate > 0 else { audioRunning = false; return }
            engine.connect(player, to: engine.mainMixerNode, format: format)

            let frames = AVAudioFrameCount(format.sampleRate) // 1 秒，循环放
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
                audioRunning = false
                return
            }
            buffer.frameLength = frames

            // 20Hz、振幅 0.003 的极轻低音：真有声音输出，系统才认；
            // 人耳基本听不见，不影响用户听别的。
            if let channels = buffer.floatChannelData {
                let amplitude: Float = 0.003
                let step = 2 * Float.pi * 20 / Float(format.sampleRate)
                for frame in 0..<Int(frames) {
                    let value = sin(Float(frame) * step) * amplitude
                    for channel in 0..<Int(format.channelCount) {
                        channels[channel][frame] = value
                    }
                }
            }

            engine.prepare()
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            audioRunning = true
        } catch {
            // 保活起不来不算模拟失败：前台模拟照样能跑，
            // 只是切后台更容易被系统挂起。调用方看 isRunning 如实提示。
            audioRunning = false
        }
    }

    /// 停止静音保活。重复调用无副作用。
    func stop() {
        audioWanted = false
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
        guard audioRunning else { return }
        haltAudio()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    // MARK: - 被打断后自动恢复

    private func haltAudio() {
        player.stop()
        engine.stop()
        if player.engine != nil { engine.detach(player) }
        audioRunning = false
    }

    /// 来电、连/断耳机、音频服务重启都会把播放停掉；只要还想要保活，
    /// 就隔半秒重试几次把它拉回来。
    private func watchForStops() {
        guard observers.isEmpty else { return }
        let names: [Notification.Name] = [
            AVAudioSession.interruptionNotification,
            AVAudioSession.mediaServicesWereResetNotification,
            AVAudioSession.routeChangeNotification,
            .AVAudioEngineConfigurationChange,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.restartIfStopped() }
            }
        }
    }

    private func restartIfStopped() {
        Task { @MainActor in
            for _ in 0..<10 {
                try? await Task.sleep(for: .milliseconds(500))
                guard audioWanted else { return }
                if engine.isRunning && player.isPlaying { return }
                haltAudio()
                start()
                if audioRunning { return }
            }
        }
    }
}
