import CoreLocation
import SwiftUI
import UniformTypeIdentifiers

/// 软件定位模拟设置卡片：配对文件、隧道、模拟状态一处看清。
///
/// 样式自带（照 ContentView 的 Material 3 卡片/列表行风格复刻，
/// 不依赖 ContentView 的私有符号）：一组一卡、圆角 28、
/// 图标圆底 + 大标题 + 灰副标题。字号 title3 起步、按钮最小高 64，
/// 方便视力障碍用户看和点。每个按钮都真干活，没有假按钮。
///
/// 用法（协调者集成时放进首页）：
/// ```swift
/// DVTSettingsCard(targetCoordinate: monitor.target?.clCoordinate)
/// ```
/// targetCoordinate 传当前目标坐标时，卡片会多一个
/// 「开始/挪到目标位置」大按钮；不传则只有状态与停止按钮，
/// 模拟的启停完全由外部逻辑（如 LocationMonitor）驱动。
struct DVTSettingsCard: View {
    @ObservedObject private var simulator: DVTLocationSimulator
    @ObservedObject private var pairingStore: PairingFileStore
    /// 当前目标坐标（WGS-84）；nil 时不显示手动开始按钮。
    private let targetCoordinate: CLLocationCoordinate2D?

    @Environment(\.colorScheme) private var colorScheme
    @State private var showImporter = false
    @State private var tunnelActive = LoopbackCheck.isTunnelActive

    init(
        simulator: DVTLocationSimulator = .shared,
        pairingStore: PairingFileStore = .shared,
        targetCoordinate: CLLocationCoordinate2D? = nil
    ) {
        self.simulator = simulator
        self.pairingStore = pairingStore
        self.targetCoordinate = targetCoordinate
    }

    // MARK: - 配色（与 ContentView 一致）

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
    private var surfaceContainer: Color { Color(.secondarySystemBackground) }
    private var onSurfaceVariant: Color { Color(.secondaryLabel) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("软件定位模拟")
                .font(.system(size: 22, weight: .bold))
                .foregroundColor(primary)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 6)

            Text("不用外设，直接让手机把模拟坐标当真定位。外设失效时靠它接管锁定。")
                .font(.title3)
                .foregroundColor(onSurfaceVariant)
                .padding(.horizontal, 20)
                .padding(.bottom, 8)

            pairingRow
            divider
            tunnelRow
            divider
            simulationRow

            VStack(spacing: 12) {
                if let targetCoordinate {
                    bigButton(
                        title: simulator.isRunning ? "把模拟位置挪到目标位置" : "开始软件定位模拟",
                        icon: "location.fill",
                        prominent: true
                    ) {
                        simulator.start(
                            latitude: targetCoordinate.latitude,
                            longitude: targetCoordinate.longitude
                        )
                    }
                }

                if simulator.isActive {
                    bigButton(
                        title: "停止软件定位模拟（回到真实定位）",
                        icon: "stop.circle.fill",
                        prominent: false,
                        destructive: true
                    ) {
                        simulator.stop()
                    }
                }

                bigButton(
                    title: pairingStore.isBusy ? "正在从 AltLoad 读取…" : "从 AltLoad 读取配对文件",
                    icon: "arrow.down.doc.fill",
                    prominent: false
                ) {
                    Task { await pairingStore.importFromAltLoad() }
                }
                .disabled(pairingStore.isBusy)

                bigButton(
                    title: "导入配对文件",
                    icon: "folder.fill",
                    prominent: false
                ) {
                    showImporter = true
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 12)
            .padding(.bottom, 16)

            Text("Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad")
                .font(.title3)
                .foregroundColor(onSurfaceVariant)
                .padding(.horizontal, 20)
                .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(surfaceContainer)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: Self.pairingFileTypes
        ) { result in
            switch result {
            case .success(let url):
                // 失败原因会写进 pairingStore.statusMessage 显示在卡片上。
                try? pairingStore.importPairingFile(from: url)
            case .failure(let error):
                pairingStore.noteExternalFailure("选文件失败：\(error.localizedDescription) 请再点一次「导入配对文件」重试。")
            }
        }
        .onAppear {
            pairingStore.refresh()
            tunnelActive = LoopbackCheck.isTunnelActive
        }
        .task {
            // 隧道开关在 WireGuard 里操作，回来时状态要跟上：
            // 每 3 秒查一次（只是读网卡地址，很便宜）。
            while !Task.isCancelled {
                tunnelActive = LoopbackCheck.isTunnelActive
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// 配对文件可选类型：.plist 为主，.mobiledevicepairing 兜底。
    private static var pairingFileTypes: [UTType] {
        var types: [UTType] = [UTType(filenameExtension: "plist") ?? .data]
        if let pairing = UTType(filenameExtension: "mobiledevicepairing") {
            types.append(pairing)
        }
        return types
    }

    // MARK: - 状态行

    private var pairingRow: some View {
        row(
            icon: pairingStore.hasPairingFile ? "checkmark.seal.fill" : "exclamationmark.triangle.fill",
            iconColor: pairingStore.hasPairingFile ? .green : .orange,
            title: pairingStore.hasPairingFile ? "配对文件已就绪" : "还没有配对文件",
            subtitle: pairingStore.statusMessage
        )
    }

    private var tunnelRow: some View {
        row(
            icon: tunnelActive ? "network" : "network.slash",
            iconColor: tunnelActive ? .green : .orange,
            title: tunnelActive ? "隧道开着" : "隧道没开",
            subtitle: tunnelActive
                ? "WireGuard 的 AltLoad 隧道开着，可以模拟。"
                : "请打开 WireGuard，把 AltLoad 隧道打开。iPhone 同时只能开一个 VPN，开别的会把这个顶掉。"
        )
    }

    private var simulationRow: some View {
        row(
            icon: simulationIcon,
            iconColor: simulationColor,
            title: simulationTitle,
            subtitle: simulator.statusText
        )
    }

    private var simulationIcon: String {
        switch simulator.state {
        case .idle: return "location.slash.fill"
        case .preparing: return "hourglass"
        case .running: return "location.fill"
        case .stopping: return "stop.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var simulationColor: Color {
        switch simulator.state {
        case .running: return .green
        case .failed: return .red
        case .preparing, .stopping: return .orange
        case .idle: return onSurfaceVariant
        }
    }

    private var simulationTitle: String {
        switch simulator.state {
        case .idle: return "模拟没开（真实定位）"
        case .preparing: return "正在准备模拟…"
        case .running: return "模拟开着"
        case .stopping: return "正在停止模拟…"
        case .failed: return "模拟失败"
        }
    }

    // MARK: - 通用组件（自带，不依赖 ContentView）

    private func row(icon: String, iconColor: Color, title: String, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 22, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: 48, height: 48)
                .background(primaryContainer)
                .clipShape(Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                Text(subtitle)
                    .font(.title3)
                    .foregroundColor(onSurfaceVariant)
            }
            Spacer()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(minHeight: 76)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)。\(subtitle)")
    }

    private var divider: some View {
        Divider().padding(.leading, 84)
    }

    private func bigButton(
        title: String,
        icon: String,
        prominent: Bool,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .semibold))
                Text(title)
                    .font(.system(size: 22, weight: .semibold))
                    .multilineTextAlignment(.leading)
                Spacer()
            }
            .foregroundColor(
                destructive ? .red : (prominent ? onPrimaryContainer : primary)
            )
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(prominent ? primaryContainer : Color(.tertiarySystemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .accessibilityLabel(title)
    }
}
