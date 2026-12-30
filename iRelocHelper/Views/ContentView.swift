import SwiftUI
import CoreLocation

/// 主界面：LSPosed 管理器式 Material 3 模板风格。
/// 一组一卡、图标 + 标题 + 灰色副标题列表行、底部悬浮岛胶囊导航、
/// 深浅色跟随系统；字号比模板大一号，方便视力障碍用户阅读。
struct ContentView: View {
    @EnvironmentObject private var monitor: LocationMonitor
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var vpn = VPNManager()
    @StateObject private var appGuard = AppLaunchGuard()

    @State private var tab: Tab = .home

    enum Tab: String, CaseIterable {
        case home = "首页"
        case apps = "应用"
        case privacy = "隐私"
        case vpn = "拦截"

        var icon: String {
            switch self {
            case .home: return "house.fill"
            case .apps: return "square.grid.2x2.fill"
            case .privacy: return "hand.raised.fill"
            case .vpn: return "shield.fill"
            }
        }
    }

    // MARK: - Material 3 色板（跟随深浅色）

    private var primary: Color {
        colorScheme == .dark
            ? Color(red: 0.72, green: 0.78, blue: 1.0)
            : Color(red: 0.27, green: 0.35, blue: 0.85)
    }
    private var primaryContainer: Color {
        colorScheme == .dark
            ? Color(red: 0.20, green: 0.26, blue: 0.55)
            : Color(red: 0.87, green: 0.90, blue: 1.0)
    }
    private var onPrimaryContainer: Color {
        colorScheme == .dark ? .white : Color(red: 0.08, green: 0.12, blue: 0.38)
    }
    private var surface: Color { Color(.systemBackground) }
    private var surfaceContainer: Color { Color(.secondarySystemBackground) }
    private var surfaceContainerHigh: Color { Color(.tertiarySystemBackground) }
    private var onSurfaceVariant: Color { Color(.secondaryLabel) }

    var body: some View {
        ZStack(alignment: .bottom) {
            surface.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    topBar
                    switch tab {
                    case .home: homePage
                    case .apps: AppsPage(manager: appGuard)
                    case .privacy: PrivacyPage(manager: appGuard)
                    case .vpn: vpnPage
                    }
                    if let message = monitor.lastErrorMessage {
                        Text(message)
                            .font(.title3)
                            .foregroundColor(.red)
                            .accessibilityLabel("错误提示：\(message)")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .padding(.bottom, 120)
            }
            floatingIsland
        }
        .onAppear {
            if !monitor.isMonitoring {
                monitor.start()
            }
        }
    }

    // MARK: - 顶栏与悬浮岛导航

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("iReloc 辅助")
                .font(.system(size: 34, weight: .bold))
            Text(statusInfo.detail)
                .font(.title3)
                .foregroundColor(onSurfaceVariant)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
    }

    private var floatingIsland: some View {
        HStack(spacing: 6) {
            ForEach(Tab.allCases, id: \.self) { item in
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { tab = item }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.icon)
                            .font(.system(size: 20, weight: .semibold))
                        if tab == item {
                            Text(item.rawValue)
                                .font(.system(size: 20, weight: .bold))
                        }
                    }
                    .foregroundColor(tab == item ? onPrimaryContainer : onSurfaceVariant)
                    .padding(.horizontal, tab == item ? 22 : 18)
                    .frame(minHeight: 56)
                    .background(tab == item ? primaryContainer : Color.clear)
                    .clipShape(Capsule())
                }
                .accessibilityLabel(item.rawValue)
                .accessibilityAddTraits(tab == item ? .isSelected : [])
            }
        }
        .padding(8)
        .background(surfaceContainerHigh.opacity(0.96))
        .clipShape(Capsule())
        .shadow(color: .black.opacity(0.18), radius: 16, y: 6)
        .padding(.bottom, 18)
    }

    // MARK: - 通用组件（一组一卡 + 列表行）

    private func card<Content: View>(title: String? = nil,
                                     @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                Text(title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundColor(primary)
                    .padding(.horizontal, 20)
                    .padding(.top, 18)
                    .padding(.bottom, 6)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceContainer)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private func row(icon: String, title: String, subtitle: String? = nil,
                     value: String? = nil, valueColor: Color = .primary,
                     showChevron: Bool = false) -> some View {
        HStack(spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(primary)
                .frame(width: 48, height: 48)
                .background(primaryContainer)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                if let subtitle {
                    Text(subtitle)
                        .font(.title3)
                        .foregroundColor(onSurfaceVariant)
                }
            }
            Spacer()
            if let value {
                Text(value)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .foregroundColor(valueColor)
            }
            if showChevron {
                Image(systemName: "chevron.right")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(onSurfaceVariant)
            }
        }
        .padding(.horizontal, 20)
        .frame(minHeight: 76)
        .contentShape(Rectangle())
    }

    private var divider: some View {
        Divider().padding(.leading, 84)
    }

    // MARK: - 首页

    private var homePage: some View {
        VStack(spacing: 20) {
            statusCard
            locationCard
            actionsCard
        }
    }

    private var statusCard: some View {
        let info = statusInfo
        return HStack(spacing: 18) {
            Image(systemName: info.icon)
                .font(.system(size: 34, weight: .bold))
                .foregroundColor(info.foreground)
                .frame(width: 72, height: 72)
                .background(info.background)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 4) {
                Text(info.title)
                    .font(.system(size: 32, weight: .bold))
                Text(info.detail)
                    .font(.title3)
                    .foregroundColor(onSurfaceVariant)
            }
            Spacer()
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceContainer)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(info.title)。\(info.detail)")
    }

    private var statusInfo: (title: String, detail: String, icon: String,
                             background: Color, foreground: Color) {
        switch monitor.lockState {
        case .locked(let distance):
            return ("已锁定",
                    monitor.targetIsSynced
                        ? "已自动同步当前模拟位置为目标，距目标 \(formatDistance(distance))。"
                        : "距目标 \(formatDistance(distance))，外设标记正常。",
                    "lock.fill", .green, .white)
        case .lockedSoftware(let distance):
            return ("已锁定（软件模拟）",
                    "距目标 \(formatDistance(distance))。来源是软件模拟，部分 App 能识别这个标记。",
                    "lock.fill", .orange, .white)
        case .waitingSoftwareTakeover(let distance):
            return ("等待软件模拟接管",
                    "外设模拟已失效，正在等软件模拟坐标接管锁定（距目标 \(formatDistance(distance))）。请确认 AltLoad 位置模拟已在目标坐标运行。",
                    "hourglass", .orange, .black)
        case .rebounded(let distance):
            return ("已回弹",
                    monitor.softwareLockEnabled
                        ? "曾锁定，现距目标 \(formatDistance(distance))。软件模拟还没接管：确认 AltLoad 位置模拟已在目标坐标运行，或重新启动 iReloc。"
                        : "曾锁定，现距目标 \(formatDistance(distance))。请重新启动 iReloc，必要时手动关开一次系统定位服务。",
                    "exclamationmark.triangle.fill", .red, .white)
        case .simulatedBySoftware:
            return ("软件模拟",
                    monitor.targetIsSynced
                        ? "当前坐标带软件模拟标记，已自动同步为目标。"
                        : "当前坐标带软件模拟标记，不是 iReloc 的外设路线。",
                    "exclamationmark.triangle.fill", .orange, .black)
        case .waiting:
            return ("等待锁定",
                    "有目标坐标，系统还没采纳到目标附近。",
                    "hourglass", .yellow, .black)
        case .noTarget:
            return ("未设目标",
                    "在 iReloc 开始模拟后，会自动同步当前模拟位置为目标，不用手动填坐标。",
                    "mappin.slash", .yellow, .black)
        case .unknown:
            return ("等待定位",
                    "还没有拿到系统定位读数。",
                    "location.slash", .yellow, .black)
        }
    }

    private var locationCard: some View {
        card(title: "当前定位") {
            if let reading = monitor.reading {
                row(icon: "arrow.up.and.down", title: "纬度",
                    value: String(format: "%.6f", reading.coordinate.latitude))
                divider
                row(icon: "arrow.left.and.right", title: "经度",
                    value: String(format: "%.6f", reading.coordinate.longitude))
                divider
                row(icon: "scope", title: "精度",
                    value: "±\(Int(reading.horizontalAccuracy.rounded())) 米")
                divider
                row(icon: "location.fill", title: "来源",
                    value: sourceLabel(reading), valueColor: sourceColor(reading))
                if let distance = monitor.distanceToTarget {
                    divider
                    row(icon: "ruler", title: "距目标", value: formatDistance(distance))
                }
                divider
                row(icon: "clock", title: "更新时间", value: timeString(reading.timestamp))
            } else {
                row(icon: "location.slash", title: "暂无读数", subtitle: authorizationHint)
            }
        }
    }

    private var actionsCard: some View {
        card(title: "操作") {
            Button { startIReloc() } label: {
                row(icon: "location.fill", title: "启动 iReloc",
                    subtitle: "按自动同步的坐标启动虚拟定位", showChevron: true)
            }
            .buttonStyle(.plain)
            divider
            Button { IRelocLink.stop() } label: {
                row(icon: "location.slash.fill", title: "停止 iReloc",
                    subtitle: "结束虚拟定位", showChevron: true)
            }
            .buttonStyle(.plain)
            divider
            Button {
                if monitor.isMonitoring { monitor.stop() } else { monitor.start() }
            } label: {
                row(icon: monitor.isMonitoring ? "stop.circle.fill" : "play.circle.fill",
                    title: monitor.isMonitoring ? "停止监测" : "开始监测",
                    subtitle: "锁定与回弹判定", showChevron: true)
            }
            .buttonStyle(.plain)
            divider
            HStack(spacing: 16) {
                Image(systemName: "lock.rotation")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(primary)
                    .frame(width: 48, height: 48)
                    .background(primaryContainer)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("软件模拟锁定")
                        .font(.system(size: 22, weight: .semibold))
                    Text(monitor.softwareLockEnabled
                        ? "已开启：外设一锁定就同步开启软件模拟"
                        : "打开后外设锁定即同步软件模拟")
                        .font(.title3)
                        .foregroundColor(onSurfaceVariant)
                }
                Spacer()
                Toggle("", isOn: $monitor.softwareLockEnabled)
                    .labelsHidden()
                    .tint(primary)
                    .accessibilityLabel("软件模拟锁定")
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 76)
            if let syncMessage = monitor.softwareSyncMessage {
                Text(syncMessage)
                    .font(.body)
                    .foregroundColor(onSurfaceVariant)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            divider
            Button { monitor.syncSoftwareSimulation() } label: {
                row(icon: "arrow.triangle.2.circlepath.circle.fill",
                    title: "同步开启软件模拟",
                    subtitle: "把目标坐标发给快捷指令，软件模拟开到同一位置",
                    showChevron: true)
            }
            .buttonStyle(.plain)
            divider
            Button {
                if let url = URL(string: "altload://location") {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                }
            } label: {
                row(icon: "location.circle.fill", title: "打开 AltLoad 位置模拟",
                    subtitle: "在 AltLoad 里把软件模拟坐标设到目标位置",
                    showChevron: true)
            }
            .buttonStyle(.plain)
            divider
            HStack(spacing: 16) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundColor(primary)
                    .frame(width: 48, height: 48)
                    .background(primaryContainer)
                    .clipShape(Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text("自动同步模拟位置")
                        .font(.system(size: 22, weight: .semibold))
                    Text("外设或软件模拟时自动设为目标")
                        .font(.title3)
                        .foregroundColor(onSurfaceVariant)
                }
                Spacer()
                Toggle("", isOn: $monitor.autoSyncSimulatedLocation)
                    .labelsHidden()
                    .tint(primary)
                    .accessibilityLabel("自动同步模拟位置")
            }
            .padding(.horizontal, 20)
            .frame(minHeight: 76)
        }
    }

    private func sourceLabel(_ reading: LocationReading) -> String {
        if reading.isSimulatedBySoftware { return "软件模拟" }
        if reading.isProducedByAccessory { return "外设产生" }
        return "真实定位"
    }

    private func sourceColor(_ reading: LocationReading) -> Color {
        if reading.isSimulatedBySoftware { return .orange }
        if reading.isProducedByAccessory { return .green }
        return .primary
    }

    private var authorizationHint: String {
        switch monitor.authorizationStatus {
        case .denied, .restricted:
            return "定位权限未开启，请到系统设置里允许本 App 使用定位，并选精确位置。"
        case .notDetermined:
            return "等待定位授权，请在弹窗里选择使用期间允许。"
        default:
            return "正在等待系统下发坐标。"
        }
    }

    // MARK: - 拦截页（VPN）

    private var vpnPage: some View {
        VStack(spacing: 20) {
            card(title: "VPN 拦截定位核验") {
                HStack(spacing: 16) {
                    Image(systemName: "shield.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundColor(primary)
                        .frame(width: 48, height: 48)
                        .background(primaryContainer)
                        .clipShape(Circle())
                    VStack(alignment: .leading, spacing: 2) {
                        Text("拦截 gs-loc 域名")
                            .font(.system(size: 22, weight: .semibold))
                        Text(vpn.statusText)
                            .font(.title3)
                            .foregroundColor(vpn.isOn ? .green : onSurfaceVariant)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { vpn.isOn },
                        set: { _ in Task { await vpn.toggle() } }
                    ))
                    .labelsHidden()
                    .tint(primary)
                    .accessibilityLabel("开启 VPN 拦截")
                }
                .padding(.horizontal, 20)
                .frame(minHeight: 76)
                divider
                row(icon: "hand.raised.fill", title: "已拦截",
                    subtitle: "只拦定位核验域名，其他流量直连",
                    value: "\(vpn.interceptCount) 次")
                if let error = vpn.lastError {
                    Text(error)
                        .font(.title3)
                        .foregroundColor(.red)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                }
            }
            if !vpn.recentIntercepts.isEmpty {
                card(title: "最近拦截") {
                    ForEach(Array(vpn.recentIntercepts.enumerated()), id: \.offset) { index, line in
                        if index > 0 { divider }
                        row(icon: "shield.slash", title: line)
                    }
                }
            }
        }
        .onAppear { vpn.refreshLog() }
    }

    // MARK: - 动作

    /// 坐标自动同步，不再手动填：有自动同步目标就按它启动 iReloc；
    /// 还没有目标（模拟没开）就只打开 iReloc，让用户在那边选位置，
    /// 开始模拟后本 App 会自动同步坐标为目标。
    private func startIReloc() {
        if !monitor.isMonitoring {
            monitor.start()
        }
        if let target = monitor.target {
            IRelocLink.start(target)
        } else if let url = URL(string: "ireloc://refresh") {
            UIApplication.shared.open(url, options: [:], completionHandler: nil)
        }
    }

    // MARK: - 格式化

    private func formatDistance(_ meters: CLLocationDistance) -> String {
        if meters < 1000 {
            return "\(Int(meters.rounded())) 米"
        }
        return String(format: "%.2f 公里", meters / 1000)
    }

    private func timeString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(LocationMonitor())
    }
}
