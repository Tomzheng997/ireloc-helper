import SwiftUI
import CoreLocation

/// 主界面：大字号、高对比，为视力障碍用户设计。
/// 一眼看清三件事：现在定位在哪、来源是什么标记、锁没锁上。
struct ContentView: View {
    @EnvironmentObject private var monitor: LocationMonitor
    @StateObject private var vpn = VPNManager()

    @State private var latitudeText = ""
    @State private var longitudeText = ""
    @State private var nameText = ""
    @State private var isGCJ02 = false
    @State private var inputError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                statusBlock
                currentLocationSection
                targetInputSection
                controlButtons
                vpnSection
                if let message = monitor.lastErrorMessage {
                    Text(message)
                        .font(.title3)
                        .foregroundColor(.red)
                        .accessibilityLabel("错误提示：\(message)")
                }
            }
            .padding(20)
        }
        .onAppear {
            prefillFromTarget()
            if !monitor.isMonitoring {
                monitor.start()
            }
        }
    }

    // MARK: - 锁定状态大色块

    private var statusBlock: some View {
        let info = statusInfo
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                Image(systemName: info.icon)
                    .font(.system(size: 44, weight: .bold))
                Text(info.title)
                    .font(.system(size: 40, weight: .bold))
            }
            Text(info.detail)
                .font(.title2)
        }
        .foregroundColor(info.foreground)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(info.background)
        .cornerRadius(20)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(info.title)。\(info.detail)")
    }

    private var statusInfo: (title: String, detail: String, icon: String,
                             background: Color, foreground: Color) {
        switch monitor.lockState {
        case .locked(let distance):
            return ("已锁定",
                    "距目标 \(formatDistance(distance))，外设标记正常。",
                    "lock.fill", .green, .white)
        case .rebounded(let distance):
            return ("已回弹",
                    "曾锁定，现距目标 \(formatDistance(distance))。请重新启动 iReloc，必要时手动关开一次系统定位服务。",
                    "exclamationmark.triangle.fill", .red, .white)
        case .simulatedBySoftware:
            return ("软件模拟",
                    "当前坐标带软件模拟标记，不是 iReloc 的外设路线。",
                    "exclamationmark.triangle.fill", .orange, .black)
        case .waiting:
            return ("等待锁定",
                    "有目标坐标，系统还没采纳到目标附近。",
                    "hourglass", .yellow, .black)
        case .noTarget:
            return ("未设目标",
                    "填入目标坐标后开始判定锁定。",
                    "mappin.slash", .yellow, .black)
        case .unknown:
            return ("等待定位",
                    "还没有拿到系统定位读数。",
                    "location.slash", .yellow, .black)
        }
    }

    // MARK: - 当前定位

    private var currentLocationSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("当前定位")
                .font(.system(size: 30, weight: .bold))

            if let reading = monitor.reading {
                Text(String(format: "纬度 %.6f", reading.coordinate.latitude))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                Text(String(format: "经度 %.6f", reading.coordinate.longitude))
                    .font(.system(size: 30, weight: .semibold, design: .monospaced))
                Text("精度 ±\(Int(reading.horizontalAccuracy.rounded())) 米")
                    .font(.title2)
                Text("来源：\(sourceLabel(reading))")
                    .font(.system(size: 28, weight: .bold))
                    .foregroundColor(sourceColor(reading))
                if let distance = monitor.distanceToTarget {
                    Text("距目标 \(formatDistance(distance))")
                        .font(.title2)
                }
                Text("更新时间 \(timeString(reading.timestamp))")
                    .font(.title3)
                    .foregroundColor(.secondary)
            } else {
                Text("暂无读数")
                    .font(.system(size: 28, weight: .semibold))
                Text(authorizationHint)
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func sourceLabel(_ reading: LocationReading) -> String {
        if reading.isSimulatedBySoftware { return "软件模拟" }
        if reading.isProducedByAccessory { return "外设产生（iReloc）" }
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

    // MARK: - 目标坐标输入

    private var targetInputSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("目标坐标")
                .font(.system(size: 30, weight: .bold))

            bigField(title: "纬度", text: $latitudeText,
                     placeholder: "例如 31.230400", keyboard: .numbersAndPunctuation)
            bigField(title: "经度", text: $longitudeText,
                     placeholder: "例如 121.473700", keyboard: .numbersAndPunctuation)
            bigField(title: "地点名称（可不填）", text: $nameText,
                     placeholder: "例如 公司", keyboard: .default)

            Toggle(isOn: $isGCJ02) {
                Text("输入为 GCJ-02（高德/腾讯坐标）")
                    .font(.title3)
            }
            .frame(minHeight: 56)

            if let inputError {
                Text(inputError)
                    .font(.title3)
                    .foregroundColor(.red)
            }

            HStack(spacing: 16) {
                bigButton(title: "应用目标", icon: "mappin.and.ellipse", color: .blue) {
                    applyTarget()
                }
                bigButton(title: "清除目标", icon: "xmark.circle", color: .gray) {
                    inputError = nil
                    monitor.setTarget(nil)
                }
            }
        }
    }

    private func bigField(title: String, text: Binding<String>,
                          placeholder: String, keyboard: UIKeyboardType) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.title3)
            TextField(placeholder, text: text)
                .font(.system(size: 26, design: .monospaced))
                .keyboardType(keyboard)
                .autocorrectionDisabled(true)
                .textInputAutocapitalization(.never)
                .frame(minHeight: 60)
                .padding(.horizontal, 14)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(14)
                .accessibilityLabel(title)
        }
    }

    // MARK: - VPN 拦截定位核验

    private var vpnSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("VPN 拦截定位核验")
                .font(.system(size: 30, weight: .bold))
            Text(vpn.statusText)
                .font(.title2)
                .foregroundColor(vpn.isOn ? .green : .secondary)
            Text("只拦截 gs-loc 定位核验域名防回弹，其他流量直连。已拦截 \(vpn.interceptCount) 次。")
                .font(.title3)
                .foregroundColor(.secondary)
            bigButton(title: vpn.isOn ? "关闭 VPN 拦截" : "开启 VPN 拦截",
                      icon: "shield.fill",
                      color: vpn.isOn ? .red : .green) {
                Task { await vpn.toggle() }
            }
            if let error = vpn.lastError {
                Text(error)
                    .font(.title3)
                    .foregroundColor(.red)
            }
            ForEach(vpn.recentIntercepts, id: \.self) { line in
                Text(line)
                    .font(.title3)
                    .foregroundColor(.secondary)
            }
        }
        .onAppear { vpn.refreshLog() }
    }

    // MARK: - 操作按钮

    private var controlButtons: some View {
        VStack(spacing: 16) {
            if monitor.isMonitoring {
                bigButton(title: "停止监测", icon: "stop.circle.fill", color: .red) {
                    monitor.stop()
                }
            } else {
                bigButton(title: "开始监测", icon: "play.circle.fill", color: .green) {
                    monitor.start()
                }
            }

            bigButton(title: "启动 iReloc", icon: "location.fill", color: .blue) {
                startIReloc()
            }
            bigButton(title: "停止 iReloc", icon: "location.slash.fill", color: .gray) {
                IRelocLink.stop()
            }

            Text("启动 iReloc 后会跳到 iReloc 界面；切回本 App 即可看锁定状态。远距离模拟若迟迟不锁定，请手动关开一次系统定位服务。")
                .font(.title3)
                .foregroundColor(.secondary)
        }
    }

    private func bigButton(title: String, icon: String, color: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 28, weight: .bold))
            .foregroundColor(.white)
            .frame(maxWidth: .infinity, minHeight: 72)
            .background(color)
            .cornerRadius(18)
        }
        .accessibilityLabel(title)
    }

    // MARK: - 动作

    /// 解析输入框并设为监测目标；成功返回目标，失败写入 inputError 并返回 nil。
    @discardableResult
    private func applyTarget() -> TargetCoordinate? {
        let latText = latitudeText.trimmingCharacters(in: .whitespaces)
        let lonText = longitudeText.trimmingCharacters(in: .whitespaces)
        guard let latitude = Double(latText), let longitude = Double(lonText) else {
            inputError = "纬度和经度要填数字，例如 31.230400 和 121.473700。"
            return nil
        }
        let name = nameText.trimmingCharacters(in: .whitespaces)
        let target = TargetCoordinate(
            latitude: latitude,
            longitude: longitude,
            altitude: nil,
            name: name.isEmpty ? nil : name,
            isGCJ02: isGCJ02
        )
        guard target.isValid else {
            inputError = "坐标超出范围：纬度要在 -90 到 90 之间，经度要在 -180 到 180 之间。"
            return nil
        }
        inputError = nil
        monitor.setTarget(target)
        return target
    }

    private func startIReloc() {
        guard let target = applyTarget() else { return }
        if !monitor.isMonitoring {
            monitor.start()
        }
        // 联动层负责拼 ireloc:// URL 并打开；iReloc 会被拉到前台。
        IRelocLink.start(target)
    }

    /// 已有目标（例如快捷指令预先设好）时，把输入框填上，方便核对。
    private func prefillFromTarget() {
        guard latitudeText.isEmpty, longitudeText.isEmpty,
              let target = monitor.target else { return }
        latitudeText = String(format: "%.6f", target.latitude)
        longitudeText = String(format: "%.6f", target.longitude)
        nameText = target.name ?? ""
        isGCJ02 = target.isGCJ02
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
