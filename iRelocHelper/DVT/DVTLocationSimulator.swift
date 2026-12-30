import CoreLocation
import Foundation
import UIKit
import os

/// DVT 软件定位模拟：不用外设，直接让 iPhone 把模拟坐标当真定位发给所有 App。
///
/// 原理（照 AltLoad 的 LocationSpoofer）：借 WireGuard 的 AltLoad 隧道
/// 连上手机自己的系统服务，挂载开发者镜像，再开 DVT 定位模拟会话。
/// 会话连接一断，手机立刻回到真实定位，所以模拟期间要一直保持：
/// 本对象在后台线程阻塞跑 Rust 侧 `ireloc_dvt_run`，同时开静音音频
/// 保活（KeepAlive）防 App 被系统挂起。
///
/// 前提，缺一不可，缺哪个就如实报哪个：
/// 1. 配对文件（PairingFileStore，优先从 AltLoad 容器读）；
/// 2. WireGuard 里 AltLoad 隧道开着（LoopbackCheck.isTunnelActive）；
/// 3. 开发者镜像下载好（DeveloperDiskImage，第一次自动下载）。
///
/// 坐标一律 WGS-84（系统定位的坐标系）。GCJ-02 目标请先用
/// TargetCoordinate.normalizedToWGS84 转换再传进来。
///
/// Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
@MainActor
final class DVTLocationSimulator: ObservableObject {
    static let shared = DVTLocationSimulator()

    private static let logger = Logger(subsystem: "com.zailang.irelochelper", category: "DVTSimulator")

    enum State: Equatable {
        /// 没在模拟，手机是真实定位。
        case idle
        /// 正在准备（下载镜像/连隧道/挂载），文案是当前一步在干什么。
        case preparing(String)
        /// 正在模拟这个坐标。
        case running(CLLocationCoordinate2D)
        /// 已点停止，等 Rust 侧会话真正结束。
        case stopping
        /// 失败，文案是大白话原因。
        case failed(String)

        static func == (a: State, b: State) -> Bool {
            switch (a, b) {
            case (.idle, .idle), (.stopping, .stopping):
                return true
            case let (.preparing(x), .preparing(y)), let (.failed(x), .failed(y)):
                return x == y
            case let (.running(x), .running(y)):
                return x.latitude == y.latitude && x.longitude == y.longitude
            default:
                return false
            }
        }
    }

    @Published private(set) var state: State = .idle
    /// 当前模拟/准备模拟的坐标；没在模拟时为 nil。
    @Published private(set) var currentCoordinate: CLLocationCoordinate2D?

    var isRunning: Bool {
        if case .running = state { return true }
        return false
    }

    /// 准备中或模拟中（重复 start 判断用）。
    var isActive: Bool {
        switch state {
        case .preparing, .running, .stopping: return true
        case .idle, .failed: return false
        }
    }

    /// 给用户看的一句话状态，大字号界面直接显示。
    var statusText: String {
        switch state {
        case .idle:
            return "软件定位模拟没开，手机现在是真实定位。"
        case .preparing(let stage):
            return stage
        case .running(let coordinate):
            return String(
                format: "软件定位模拟开着，位置锁在 %.6f, %.6f。关掉本 App 或点停止，手机会回到真实定位。",
                coordinate.latitude, coordinate.longitude
            )
        case .stopping:
            return "正在停止软件定位模拟，手机马上回到真实定位…"
        case .failed(let message):
            return "软件定位模拟失败：\(message)"
        }
    }

    private let pairingStore: PairingFileStore
    private let keepAlive = KeepAlive.shared

    /// 准备阶段坐标又变了：先记下，会话一通就 update 过去，
    /// 不用把整个准备流程重开。
    private var pendingCoordinate: CLLocationCoordinate2D?
    /// 准备还没完成就点了停止：会话一通立刻停掉。
    private var stopRequested = false
    /// 用户手动停过：之后 update() 不许自作主张把模拟重新打开，
    /// 必须等下一次明确 start()。
    private var manuallyStopped = false
    /// 本次会话的隧道应答端是不是我们开的。
    /// 本来就开着（比如 AltLoad 在应答）就不要替别人关。
    private var startedLoopbackResponder = false
    /// 当前会话任务；同一时间只许一个。
    private var sessionTask: Task<Void, Never>?

    init(pairingStore: PairingFileStore = .shared) {
        self.pairingStore = pairingStore
    }

    // MARK: - 对外接口

    /// 开始模拟到这个坐标（WGS-84）。
    ///
    /// - 已在模拟/准备同一个位置（1 米内）：什么都不做，不重开会话。
    /// - 已在模拟别的位置：直接 update 过去，不断开重连。
    /// - 没在模拟：走完整准备流程（查配对文件→查隧道→开应答端→
    ///   下载镜像→查端口→阻塞跑 Rust 会话）。
    func start(latitude: Double, longitude: Double) {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        guard CLLocationCoordinate2DIsValid(coordinate) else {
            state = .failed("坐标不对（纬度 \(latitude)，经度 \(longitude)），没法模拟。")
            return
        }
        manuallyStopped = false

        switch state {
        case .running, .preparing:
            if let current = state.isRunningCoordinate ?? currentCoordinate {
                if Self.distance(from: current, to: coordinate) <= 1 {
                    return // 同一个位置，不重开
                }
                update(latitude: latitude, longitude: longitude)
                return
            }
        case .stopping:
            // 正在停：记下新坐标，停完自动按新坐标重新开。
            pendingCoordinate = coordinate
            return
        case .idle, .failed:
            break
        }

        stopRequested = false
        pendingCoordinate = nil
        currentCoordinate = coordinate
        state = .preparing("正在准备软件定位模拟…")
        sessionTask = Task { await runSession(coordinate) }
    }

    /// 模拟中把位置挪到新坐标，不断开会话。
    ///
    /// 准备阶段调用会记下新坐标，会话一通就挪过去。
    /// 没在模拟时调用：若之前开过且不是用户手动停的，按新坐标重新开；
    /// 用户手动停过、或从没开过，则忽略（不自作主张开模拟）。
    func update(latitude: Double, longitude: Double) {
        let coordinate = CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
        guard CLLocationCoordinate2DIsValid(coordinate) else { return }

        switch state {
        case .running:
            currentCoordinate = coordinate
            state = .running(coordinate)
            ireloc_dvt_location_update(latitude, longitude)
        case .preparing:
            pendingCoordinate = coordinate
            currentCoordinate = coordinate
        case .stopping:
            pendingCoordinate = coordinate
        case .idle, .failed:
            if !manuallyStopped, currentCoordinate != nil {
                start(latitude: latitude, longitude: longitude)
            }
        }
    }

    /// 停止模拟，手机回到真实定位。重复调用无副作用。
    func stop() {
        manuallyStopped = true
        pendingCoordinate = nil
        switch state {
        case .idle:
            return
        case .failed:
            state = .idle
            currentCoordinate = nil
            return
        case .preparing, .running, .stopping:
            stopRequested = true
            state = .stopping
            // Rust 侧收到停止后，阻塞中的 ireloc_dvt_run 会返回，
            // runSession 收尾时把状态落到 idle、关保活与应答端。
            ireloc_dvt_location_stop()
        }
    }

    // MARK: - 会话主流程

    private func runSession(_ coordinate: CLLocationCoordinate2D) async {
        defer {
            keepAlive.stop()
            if startedLoopbackResponder {
                ireloc_dvt_loopback_stop()
                startedLoopbackResponder = false
            }
            sessionTask = nil
        }

        // 1. 配对文件：没有就直接说清，不往下试。
        pairingStore.refresh()
        guard pairingStore.hasPairingFile else {
            finishWithFailure("还没有配对文件。请先在下方点「从 AltLoad 读取」拿一份，或「导入配对文件」手动选一份，再开模拟。")
            return
        }

        // 2. 隧道：没开就直接说清。应答端由我们开（本来开着就不动它）。
        if !LoopbackCheck.isTunnelActive {
            // 自动跳 WireGuard 开隧道，回来后自动继续。
            state = .preparing("正在打开 WireGuard，请打开 AltLoad 隧道")
            if let url = URL(string: "wireguard://") {
                await UIApplication.shared.open(url)
            }
            var waited = 0
            while !LoopbackCheck.isTunnelActive && waited < 120 && !stopRequested {
                try? await Task.sleep(for: .seconds(1))
                waited += 1
            }
            guard LoopbackCheck.isTunnelActive else {
                finishWithFailure("隧道没开。打开 WireGuard 的 AltLoad 隧道后再试。")
                return
            }
        }
        if !ireloc_dvt_loopback_is_running() {
            if ireloc_dvt_loopback_start() != 0 {
                let reason = Self.takeLoopbackError()
                finishWithFailure("隧道应答端没开起来\(reason.isEmpty ? "" : "：\(reason)")。可能 AltLoad 或 SideStore 正占着隧道，先把它们从后台划掉再试。")
                return
            }
            startedLoopbackResponder = true
        }

        // 3. 静音保活：模拟全程开着，防切后台被系统挂起断连。
        keepAlive.start()

        // 4. 开发者镜像：第一次要下载，进度如实显示。
        let ddiDirectory: URL
        do {
            state = .preparing(
                DeveloperDiskImage.isDownloaded
                    ? "正在连手机的系统服务…"
                    : "第一次模拟要先下载开发者镜像…"
            )
            ddiDirectory = try await DeveloperDiskImage.ensureDownloaded { [weak self] stage, _ in
                guard let self, case .preparing = self.state else { return }
                self.state = .preparing(stage)
            }
        } catch is CancellationError {
            finishStopped()
            return
        } catch {
            finishWithFailure(error.localizedDescription)
            return
        }

        if stopRequested {
            finishStopped()
            return
        }

        // 5. 查 remotepairingd 端口（Bonjour），拼 endpoints。
        state = .preparing("正在找手机配对服务的端口…")
        let endpoints = await LoopbackCheck.endpoints()

        if stopRequested {
            finishStopped()
            return
        }

        // 6. 拼 FFI 的 config / request JSON。
        let target = pendingCoordinate ?? coordinate
        currentCoordinate = target
        let config: [String: Any] = [
            "pairing_file_path": PairingFileStore.fileURL.path,
            "host_name": "iRelocHelper",
            "endpoints": endpoints.map(\.jsonObject),
        ]
        let request: [String: Any] = [
            "op": "simulate_location",
            "lat": target.latitude,
            "lon": target.longitude,
            "ddiDir": ddiDirectory.path,
        ]
        guard let configJSON = Self.jsonString(config),
              let requestJSON = Self.jsonString(request) else {
            finishWithFailure("内部出错：模拟参数拼不出来，请重试。")
            return
        }

        state = .preparing("正在连手机、挂载开发者镜像，稍等几秒…")

        // 7. 后台线程阻塞跑 Rust 会话，直到 stop() 或出错才返回。
        //    progress 回调在任意线程触发，转回主线程更新状态文案。
        let box = ProgressBox { [weak self] stage, _ in
            Task { @MainActor in self?.handleProgress(stage) }
        }
        let (code, output) = await Self.runBlocking(
            configJSON: configJSON,
            requestJSON: requestJSON,
            box: box
        )
        withExtendedLifetime(box) {}

        // 8. 收尾：分清“用户停的”“正常结束”“真失败”。
        if stopRequested || code == 0 {
            finishStopped()
            // 停止途中又 start 了新坐标：停完立刻按新坐标开。
            if let pending = pendingCoordinate {
                pendingCoordinate = nil
                manuallyStopped = false
                start(latitude: pending.latitude, longitude: pending.longitude)
            }
            return
        }

        let detail = Self.errorMessage(fromOutput: output, code: code)
        if !LoopbackCheck.isTunnelActive {
            finishWithFailure("隧道断了，模拟停了。请打开 WireGuard 确认 AltLoad 隧道开着，再重新开模拟。")
        } else {
            finishWithFailure(detail)
        }
    }

    /// Rust 侧进度阶段 → 中文大白话状态。
    /// 阶段文案来自 Rust 侧（英文为主），按关键词翻译；
    /// 认不出的原文照样显示，不藏着。
    private func handleProgress(_ stage: String) {
        guard isActive, !stopRequested else { return }
        let lower = stage.lowercased()

        if lower.contains("simulat") && (lower.contains("location") || lower.contains("active") || lower.contains("started")) {
            // 会话通了：准备期间坐标变过的话，先挪到最新坐标。
            if let pending = pendingCoordinate {
                pendingCoordinate = nil
                currentCoordinate = pending
                ireloc_dvt_location_update(pending.latitude, pending.longitude)
                state = .running(pending)
            } else if let currentCoordinate {
                state = .running(currentCoordinate)
            }
            return
        }

        guard case .preparing = state else { return }
        if lower.contains("tunnel") || lower.contains("connect") {
            state = .preparing("正在通过隧道连手机的系统服务…")
        } else if lower.contains("pair") || lower.contains("auth") {
            state = .preparing("正在用配对文件验证身份…")
        } else if lower.contains("mount") || lower.contains("disk image") || lower.contains("ddi") || lower.contains("cryptex") {
            state = .preparing("正在挂载开发者镜像，第一次可能要等十几秒…")
        } else if lower.contains("developer") || lower.contains("dvt") {
            state = .preparing("正在打开开发者服务…")
        } else if !stage.isEmpty {
            state = .preparing(stage)
        }
    }

    private func finishStopped() {
        state = .idle
        if !manuallyStopped {
            // 不是用户停的（会话自己结束）：保留坐标，
            // 之后 update() 还能按新坐标自动重开。
        } else {
            currentCoordinate = nil
        }
        stopRequested = false
    }

    private func finishWithFailure(_ message: String) {
        Self.logger.error("软件定位模拟失败：\(message, privacy: .public)")
        state = .failed(message)
        stopRequested = false
    }

    // MARK: - FFI 阻塞调用

    /// 在专用后台队列阻塞调用 ireloc_dvt_run，返回 (返回码, out_json 文本)。
    private nonisolated static func runBlocking(
        configJSON: String,
        requestJSON: String,
        box: ProgressBox
    ) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue(label: "ireloc.dvt.session", qos: .userInitiated).async {
                var out: UnsafeMutablePointer<CChar>?
                let ctx = Unmanaged.passUnretained(box).toOpaque()
                let code = configJSON.withCString { configPtr in
                    requestJSON.withCString { requestPtr in
                        ireloc_dvt_run(configPtr, requestPtr, dvtProgressCallback, ctx, &out)
                    }
                }
                let text = out.map { String(cString: $0) } ?? ""
                if let out { ireloc_dvt_free_string(out) }
                continuation.resume(returning: (code, text))
            }
        }
    }

    /// 取隧道应答端的错误文案（取完释放 Rust 侧字符串）。
    private nonisolated static func takeLoopbackError() -> String {
        guard let pointer = ireloc_dvt_loopback_error() else { return "" }
        defer { ireloc_dvt_free_string(pointer) }
        return String(cString: pointer)
    }

    /// out_json 里抠错误文案：可能是 {"error":"..."}、{"message":"..."}，
    /// 也可能就是一句纯文本。都抠不到就报返回码，不编原因。
    private nonisolated static func errorMessage(fromOutput output: String, code: Int32) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let data = trimmed.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            for key in ["error", "message", "detail"] {
                if let value = object[key] as? String, !value.isEmpty {
                    return Self.friendlyError(value)
                }
            }
        }
        if !trimmed.isEmpty {
            return Self.friendlyError(trimmed)
        }
        return "模拟会话没开起来（错误码 \(code)）。请确认隧道开着、配对文件没过期，再试一次；还不行就重启手机后再试。"
    }

    /// 常见英文报错翻成大白话，并给出下一步怎么办。
    private nonisolated static func friendlyError(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.contains("tunnel") || lower.contains("connection refused") || lower.contains("timed out") || lower.contains("timeout") {
            return "连不上手机的系统服务（\(raw)）。请确认 WireGuard 里 AltLoad 隧道开着，且没有别的 VPN 把它顶掉，再试一次。"
        }
        if lower.contains("pairing") || lower.contains("auth") || lower.contains("trust") {
            return "配对验证没通过（\(raw)）。配对文件可能过期了：重新点「从 AltLoad 读取」拿一份最新的，再开模拟。"
        }
        if lower.contains("mount") || lower.contains("disk image") || lower.contains("ddi") || lower.contains("cryptex") {
            return "开发者镜像挂载失败（\(raw)）。请确认手机「设置 > 隐私与安全性 > 开发者模式」已打开，重启手机后再试。"
        }
        if lower.contains("developer mode") {
            return "手机的开发者模式没打开（\(raw)）。请到「设置 > 隐私与安全性 > 开发者模式」打开它（会重启手机），再开模拟。"
        }
        return raw
    }

    private nonisolated static func jsonString(_ object: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func distance(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }
}

private extension DVTLocationSimulator.State {
    var isRunningCoordinate: CLLocationCoordinate2D? {
        if case .running(let coordinate) = self { return coordinate }
        return nil
    }
}

// MARK: - progress 回调桥

/// 把 Rust 侧 progress 回调转成 Swift 闭包。
/// 回调在任意线程触发，handler 内部自行切回主线程。
private final class ProgressBox: @unchecked Sendable {
    let handler: (String, Double?) -> Void
    init(_ handler: @escaping (String, Double?) -> Void) { self.handler = handler }
}

/// C 回调：签名与 ireloc_dvt_ffi.h 的 progress_cb 一致
/// （void (*)(void *ctx, const char *stage, double fraction)，
/// fraction < 0 表示进度不确定）。
private let dvtProgressCallback: @convention(c) (UnsafeMutableRawPointer?, UnsafePointer<CChar>?, Double) -> Void = { ctx, stage, fraction in
    guard let ctx, let stage else { return }
    let box = Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue()
    let text = String(cString: stage)
    box.handler(text, fraction < 0 ? nil : fraction)
}
