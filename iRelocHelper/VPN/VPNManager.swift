import Foundation
import NetworkExtension

/// VPN（DNS 拦截定位核验）管理。
///
/// 原理：PacketTunnel 扩展只接管 DNS 查询，拦截
/// gs-loc.apple.com / gs-loc-cn.apple.com——iOS locationd 用这两个
/// 域名按附近 Wi-Fi/基站核验真实位置，远距离虚拟定位回弹的主因。
/// 其他域名正常转发上游 DNS，其他流量不进隧道、直连不受影响。
///
/// 注意：Network Extension 权限（packet-tunnel-provider）免费
/// Apple ID 签名通常不授予，AltStore 重签名后隧道可能启动失败
/// （permission denied）。失败时本类把错误如实报到界面，不假报成功；
/// 那种情况下继续用代理 App（Clash 等）的 gs-loc REJECT 规则。
@MainActor
final class VPNManager: ObservableObject {
    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var interceptCount: Int = 0
    @Published private(set) var recentIntercepts: [String] = []
    @Published private(set) var lastError: String?

    static let appGroup = "group.com.zailang.irelochelper"
    static let tunnelBundleID = "com.zailang.irelochelper.tunnel"
    static let defaultBlocklist = ["gs-loc.apple.com", "gs-loc-cn.apple.com"]

    private var manager: NETunnelProviderManager?
    private var observer: NSObjectProtocol?

    var isOn: Bool { status == .connected || status == .connecting }

    var statusText: String {
        switch status {
        case .connected: return "已开启，正在拦截定位核验"
        case .connecting: return "正在开启…"
        case .disconnecting: return "正在关闭…"
        case .disconnected: return "已关闭"
        case .invalid: return "未配置"
        case .reasserting: return "重新连接中…"
        @unknown default: return "未知状态"
        }
    }

    init() {
        refreshLog()
        Task { await loadManager() }
    }

    func loadManager() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            manager = managers.first
            status = manager?.connection.status ?? .invalid
            observeStatus()
        } catch {
            lastError = "读取 VPN 配置失败：\(error.localizedDescription)"
        }
    }

    func toggle() async {
        if isOn {
            manager?.connection.stopVPNTunnel()
        } else {
            await start()
        }
        refreshLog()
    }

    private func start() async {
        lastError = nil
        do {
            let mgr = manager ?? NETunnelProviderManager()
            let proto = NETunnelProviderProtocol()
            proto.providerBundleIdentifier = Self.tunnelBundleID
            proto.serverAddress = "iReloc DNS 拦截"
            mgr.protocolConfiguration = proto
            mgr.localizedDescription = "iReloc定位拦截"
            mgr.isEnabled = true
            try await mgr.saveToPreferences()
            try await mgr.loadFromPreferences()
            manager = mgr
            observeStatus()
            try mgr.connection.startVPNTunnel()
        } catch {
            lastError = "VPN 启动失败：\(error.localizedDescription)。"
                + "免费签名通常不授予 Network Extension 权限，"
                + "若如此请继续用 Clash 的 gs-loc REJECT 规则防回弹。"
        }
    }

    private func observeStatus() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        guard let connection = manager?.connection else { return }
        observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: connection, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.status = connection.status
                self?.refreshLog()
            }
        }
    }

    /// 从 App Group 读扩展写的拦截日志与计数
    func refreshLog() {
        let defaults = UserDefaults(suiteName: Self.appGroup)
        interceptCount = defaults?.integer(forKey: "vpn.interceptCount") ?? 0
        let log = defaults?.stringArray(forKey: "vpn.interceptLog") ?? []
        recentIntercepts = log.suffix(10).reversed().map { entry in
            let parts = entry.split(separator: "|", maxSplits: 2).map(String.init)
            guard parts.count >= 2, let ts = Double(parts[0]) else { return entry }
            let time = DateFormatter()
            time.dateFormat = "HH:mm:ss"
            return "\(time.string(from: Date(timeIntervalSince1970: ts))) 拦截 \(parts[1])"
        }
    }
}
