import Foundation
import CoreLocation
import Combine
import UIKit

/// 系统定位监测器。
///
/// 辅助 App 自己订阅 CoreLocation，读到的就是 locationd 下发给所有 App 的
/// 同一份坐标（目标 App 看到的也是这一份）。iReloc 没有状态查询接口，
/// 是否锁定只能靠这里自查：与目标距离 < 25m 且带「外设产生」标记。
///
/// 权限：初版只申请「使用期间」定位，前台仪表盘足够用。
/// 「始终」权限 + 后台定位 + 画中画保活放到第二版再验证，
/// Info.plist 里已预留 NSLocationAlwaysAndWhenInUseUsageDescription 与
/// location 后台模式，届时把 requestWhenInUseAuthorization 换成
/// requestAlwaysAuthorization 并打开 allowsBackgroundLocationUpdates。
final class LocationMonitor: NSObject, ObservableObject, CLLocationManagerDelegate {

    /// 最近一次系统定位读数；还没有读数时为 nil。
    @Published private(set) var reading: LocationReading?
    /// 当前锁定判定。
    @Published private(set) var lockState: LockState = .unknown
    /// 当前目标坐标；nil 表示只显示当前定位、不判锁定。
    @Published private(set) var target: TargetCoordinate?
    /// 定位授权状态，供界面提示用户去设置里开权限。
    @Published private(set) var authorizationStatus: CLAuthorizationStatus
    /// 是否正在监测。
    @Published private(set) var isMonitoring: Bool = false
    /// 最近一次定位错误的人话描述；无错误时为 nil。
    @Published private(set) var lastErrorMessage: String?
    /// 自动同步当前模拟位置：读数带外设产生或软件模拟标记时，
    /// 自动把当前位置设为目标，不用手动填坐标。默认开，持久化。
    @Published var autoSyncSimulatedLocation: Bool {
        didSet {
            UserDefaults.standard.set(autoSyncSimulatedLocation,
                                      forKey: Self.autoSyncDefaultsKey)
            if autoSyncSimulatedLocation, let reading {
                syncTargetIfSimulated(reading)
                lockState = evaluate(reading)
            }
        }
    }
    /// 软件模拟锁定模式：显式开启后，带「软件模拟」标记的读数也按锁定处理
    /// （开关控制，默认关，持久化）。外设模拟失效后，只要软件模拟
    /// （如 AltLoad 位置模拟）还在目标坐标运行，就继续按锁定判定；
    /// 失效瞬间读数短暂变真实定位时进入接管宽限，不立刻报回弹。
    /// 默认情况下软件模拟只报 simulatedBySoftware，不当作锁定，
    /// 避免和 iReloc 外设路线混淆。
    @Published var softwareLockEnabled: Bool {
        didSet {
            UserDefaults.standard.set(softwareLockEnabled,
                                      forKey: Self.softwareLockDefaultsKey)
            if !softwareLockEnabled {
                // 关开关就停掉本 App 开的软件模拟，不留着继续锁。
                Task { @MainActor in DVTLocationSimulator.shared.stop() }
            }
            if let reading {
                lockState = evaluate(reading)
            }
        }
    }
    private static let softwareLockDefaultsKey = "location.softwareLockEnabled"

    /// 软件模拟同步状态的人话提示（首页开关下方显示）。
    @Published private(set) var softwareSyncMessage: String?
    /// 上次已同步给软件模拟的坐标：同一位置不重复触发快捷指令，
    /// 目标移动超过 25 米才重新同步。
    private var lastSoftwareSyncCoordinate: CLLocationCoordinate2D?
    private var lastSoftwareSyncAt: Date?
    /// 同步走用户建的快捷指令（里面放 AltLoad 的
    /// Set Location to Coordinates 动作）：辅助 App 没法直接调用
    /// 别的 App 的快捷指令动作，只能用 URL 把坐标发过去运行。
    static let softwareSyncShortcutName = "软件模拟锁定"

    /// 当前目标是不是自动同步来的（界面标注用）。
    @Published private(set) var targetIsSynced: Bool = false

    private static let autoSyncDefaultsKey = "location.autoSyncSimulated"

    /// 锁定阈值（米）：与 iReloc 路线锁定用的 25m 一致。
    static let lockDistanceThreshold: CLLocationDistance = 25
    /// 回弹阈值（米）：曾锁定后偏离到这个距离以外判定回弹。
    static let reboundDistanceThreshold: CLLocationDistance = 100

    private let manager = CLLocationManager()
    /// 本目标下是否曾经锁定过；回弹判定以此为前提，换目标时清零。
    private var hasLockedOnce = false
    /// 最近一次锁定读数的时间：外设失效后软件模拟接管宽限以此计时。
    private var lastLockedAt: Date?
    /// 外设失效后等待软件模拟接管的宽限（秒）。宽限内不报回弹，
    /// 显示「等待软件模拟接管」；超时仍是真实定位才报回弹，
    /// 不假装还锁着（此时其他 App 看到的也是真实定位）。
    static let softwareTakeoverGrace: TimeInterval = 60

    private static let targetLatitudeKey = "location.target.latitude"
    private static let targetLongitudeKey = "location.target.longitude"
    private static let targetNameKey = "location.target.name"
    private static let targetSyncedKey = "location.target.synced"
    private static let hasLockedOnceKey = "location.hasLockedOnce"

    /// 持久化目标：外设失效、App 被系统杀掉重开后，目标还在，
    /// 软件模拟坐标一到就能继续判锁定，不用重新同步。
    private func persistTarget() {
        let defaults = UserDefaults.standard
        if let target {
            defaults.set(target.latitude, forKey: Self.targetLatitudeKey)
            defaults.set(target.longitude, forKey: Self.targetLongitudeKey)
            defaults.set(target.name, forKey: Self.targetNameKey)
            defaults.set(targetIsSynced, forKey: Self.targetSyncedKey)
            defaults.set(hasLockedOnce, forKey: Self.hasLockedOnceKey)
        } else {
            defaults.removeObject(forKey: Self.targetLatitudeKey)
            defaults.removeObject(forKey: Self.targetLongitudeKey)
            defaults.removeObject(forKey: Self.targetNameKey)
            defaults.removeObject(forKey: Self.targetSyncedKey)
            defaults.removeObject(forKey: Self.hasLockedOnceKey)
        }
    }

    override init() {
        authorizationStatus = manager.authorizationStatus
        autoSyncSimulatedLocation =
            UserDefaults.standard.object(forKey: Self.autoSyncDefaultsKey) as? Bool ?? true
        softwareLockEnabled =
            UserDefaults.standard.object(forKey: Self.softwareLockDefaultsKey) as? Bool ?? false
        // 恢复上次目标（外设失效/App 重开后软件模拟仍可接管锁定）
        if let latitude = UserDefaults.standard.object(
                forKey: Self.targetLatitudeKey) as? Double,
           let longitude = UserDefaults.standard.object(
                forKey: Self.targetLongitudeKey) as? Double {
            target = TargetCoordinate(
                latitude: latitude, longitude: longitude, altitude: nil,
                name: UserDefaults.standard.string(forKey: Self.targetNameKey),
                isGCJ02: false)
            targetIsSynced = UserDefaults.standard.bool(forKey: Self.targetSyncedKey)
            hasLockedOnce = UserDefaults.standard.bool(forKey: Self.hasLockedOnceKey)
        }
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .otherNavigation
        // 监测期间不要让系统自动暂停更新，否则回弹检测会断档。
        manager.pausesLocationUpdatesAutomatically = false
    }

    // MARK: - 启停

    /// 开始监测。未决定权限时先申请「使用期间」授权；
    /// 用户在弹窗里同意后，locationManagerDidChangeAuthorization 会补启动。
    func start() {
        isMonitoring = true
        lastErrorMessage = nil
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
            // 先挂上更新请求，用户同意后系统会直接开始下发。
            manager.startUpdatingLocation()
        case .authorizedWhenInUse, .authorizedAlways:
            manager.startUpdatingLocation()
        case .denied, .restricted:
            lastErrorMessage = "定位权限未开启，请到系统设置里允许本 App 使用定位。"
        @unknown default:
            manager.startUpdatingLocation()
        }
        authorizationStatus = manager.authorizationStatus
    }

    /// 停止监测。保留最后读数与锁定状态，界面仍可回看。
    func stop() {
        isMonitoring = false
        manager.stopUpdatingLocation()
    }

    // MARK: - 目标

    /// 设置（或清除）目标坐标，并立即用最近一次读数重新判定。
    /// 换目标后「曾锁定」记忆清零，避免旧目标的锁定误报新目标回弹。
    func setTarget(_ newTarget: TargetCoordinate?) {
        // GCJ-02 目标先逆纠偏到 WGS-84 再判距离（系统读数是 WGS-84）
        target = newTarget?.normalizedToWGS84
        targetIsSynced = false
        hasLockedOnce = false
        lastLockedAt = nil
        persistTarget()
        if let reading {
            lockState = evaluate(reading)
        } else {
            lockState = newTarget == nil ? .unknown : .waiting
        }
    }

    /// 自动同步：读数带外设产生（iReloc）或软件模拟（AltLoad DVT 等）
    /// 标记时，把当前位置设为目标。模拟位置移动超过 10 米就跟随更新；
    /// 标记消失（回弹到真实定位）时不跟随，保留最后同步目标判回弹。
    private func syncTargetIfSimulated(_ reading: LocationReading) {
        guard autoSyncSimulatedLocation,
              reading.isProducedByAccessory || reading.isSimulatedBySoftware
        else { return }
        if let target,
           Self.distance(from: reading.coordinate, to: target.clCoordinate) <= 10 {
            targetIsSynced = true
            persistTarget()
            return
        }
        target = TargetCoordinate(
            latitude: reading.coordinate.latitude,
            longitude: reading.coordinate.longitude,
            altitude: nil,
            name: reading.isProducedByAccessory ? "iReloc 当前模拟位置" : "当前软件模拟位置",
            isGCJ02: false
        )
        targetIsSynced = true
        hasLockedOnce = true
        persistTarget()
    }

    /// 当前读数与目标的距离（米）；缺读数或缺目标时为 nil。
    var distanceToTarget: CLLocationDistance? {
        guard let reading, let target else { return nil }
        return Self.distance(from: reading.coordinate, to: target.clCoordinate)
    }

    // MARK: - 等待锁定

    /// 轮询等待锁定，超时或被取消返回 false。
    /// 供快捷指令联动用：启动 iReloc 后等这里返回 true 再打开目标 App。
    /// 若尚未开始监测，会自动 start()。
    func waitForLock(timeout: TimeInterval = 30) async -> Bool {
        if !isMonitoring {
            start()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if Task.isCancelled { return false }
            if isLocked(lockState) { return true }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return isLocked(lockState)
    }

    /// 锁定判定：外设锁定与软件模拟锁定都算。
    func isLocked(_ state: LockState) -> Bool {
        switch state {
        case .locked, .lockedSoftware: return true
        default: return false
        }
    }

    // MARK: - 锁定判定

    /// 纯判定逻辑，输入一次读数输出锁定状态。
    /// 规则：
    /// - 软件模拟标记：
    ///   - 未开启「软件模拟锁定」→ simulatedBySoftware（那不是 iReloc 路线）；
    ///   - 已开启 → 距离 < 25m 视为 lockedSoftware，曾锁定后偏离 >= 100m 视为 rebounded；
    /// - 无目标报 noTarget；
    /// - 距离 < 25m 且外设标记为真 → locked；
    /// - 曾锁定后距离 >= 100m 或外设标记消失 → rebounded；
    /// - 其余（还没锁上、或锁定后小幅漂移 25~100m 且标记还在）→ waiting。
    private func evaluate(_ reading: LocationReading) -> LockState {
        if reading.isSimulatedBySoftware {
            guard softwareLockEnabled else { return .simulatedBySoftware }
            guard let target else { return .noTarget }
            let distance = Self.distance(from: reading.coordinate, to: target.clCoordinate)
            if distance < Self.lockDistanceThreshold {
                hasLockedOnce = true
                lastLockedAt = reading.timestamp
                persistTarget()
                return .lockedSoftware(distance: distance)
            }
            if hasLockedOnce && distance >= Self.reboundDistanceThreshold {
                return .rebounded(distance: distance)
            }
            if hasLockedOnce {
                return .waitingSoftwareTakeover(distance: distance)
            }
            return .waiting
        }
        guard let target else {
            return .noTarget
        }
        let distance = Self.distance(from: reading.coordinate, to: target.clCoordinate)
        if distance < Self.lockDistanceThreshold && reading.isProducedByAccessory {
            hasLockedOnce = true
            lastLockedAt = reading.timestamp
            persistTarget()
            return .locked(distance: distance)
        }
        // 外设失效瞬间读数会短暂变回真实定位：软件模拟锁定开着时，
        // 给软件模拟一段接管宽限，宽限内不报回弹；软件模拟坐标
        // 一到目标（上面的软件分支）就继续锁定。宽限超时仍是
        // 真实定位才报回弹，不假装锁着。
        if softwareLockEnabled, hasLockedOnce, let lastLockedAt,
           reading.timestamp.timeIntervalSince(lastLockedAt)
               <= Self.softwareTakeoverGrace {
            return .waitingSoftwareTakeover(distance: distance)
        }
        if hasLockedOnce
            && (distance >= Self.reboundDistanceThreshold || !reading.isProducedByAccessory) {
            return .rebounded(distance: distance)
        }
        return .waiting
    }

    /// 外设锁定一成立就把同一坐标同步开启软件模拟：两条路线同时
    /// 锁在同一位置，外设掉了软件模拟还在，不用等失效再接管。
    /// 只在目标变化时触发一次，不反复跳快捷指令。
    private func syncSoftwareSimulationIfNeeded(_ reading: LocationReading) {
        guard softwareLockEnabled, reading.isProducedByAccessory,
              case .locked = lockState, let target else { return }
        if let last = lastSoftwareSyncCoordinate,
           Self.distance(from: last, to: target.clCoordinate)
               <= Self.lockDistanceThreshold {
            return
        }
        if let lastSoftwareSyncAt,
           Date().timeIntervalSince(lastSoftwareSyncAt) < 30 {
            return
        }
        syncSoftwareSimulation()
    }

    /// App 内直接开启 DVT 软件模拟到当前目标坐标（照搬 AltLoad 链路，
    /// 见 iRelocHelper/DVT/）。手动按钮也走这里。
    /// 快捷指令路线保留为兜底（syncSoftwareSimulationViaShortcut）：
    /// 直接版首次可能卡配对文件/隧道，兜底不断粮。
    func syncSoftwareSimulation() {
        guard let target else {
            softwareSyncMessage = "还没有目标坐标：先在 iReloc 开始模拟，同步到目标后再开软件模拟。"
            return
        }
        let coordinate = target.clCoordinate
        lastSoftwareSyncCoordinate = coordinate
        lastSoftwareSyncAt = Date()
        Task { @MainActor in
            DVTLocationSimulator.shared.start(latitude: coordinate.latitude,
                                             longitude: coordinate.longitude)
        }
        softwareSyncMessage =
            "已在本 App 内直接开启软件模拟到目标位置；外设掉了也能继续锁定。状态看下方「软件模拟（直接开启）」卡片。"
    }

    /// 兜底：把当前目标坐标发给快捷指令「软件模拟锁定」运行，
    /// 由里面的 AltLoad 动作把软件模拟开到同一位置。
    func syncSoftwareSimulationViaShortcut() {
        guard let target else {
            softwareSyncMessage = "还没有目标坐标：先在 iReloc 开始模拟，同步到目标后再开软件模拟。"
            return
        }
        let coordinate = target.clCoordinate
        let text = String(format: "%.6f,%.6f",
                          coordinate.latitude, coordinate.longitude)
        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "run-shortcut"
        components.queryItems = [
            URLQueryItem(name: "name", value: Self.softwareSyncShortcutName),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: text),
        ]
        guard let url = components.url else { return }
        lastSoftwareSyncCoordinate = coordinate
        lastSoftwareSyncAt = Date()
        softwareSyncMessage =
            "已把目标坐标发给快捷指令「\(Self.softwareSyncShortcutName)」，软件模拟会开到同一位置；外设掉了也能继续锁定。若快捷指令还没建，先按下方说明建一次。"
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
    }

    private static func distance(from a: CLLocationCoordinate2D,
                                 to b: CLLocationCoordinate2D) -> CLLocationDistance {
        CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    // MARK: - CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last,
              location.horizontalAccuracy >= 0 else { return }
        // sourceInformation 是 iOS 15+ 的可选属性：
        // isProducedByAccessory = 外设产生（iReloc 虚拟外设的特征），
        // isSimulatedBySoftware = 软件模拟（爱思等工具的特征）。
        // 系统没给来源信息时按真实定位处理（两个标记都为 false）。
        let newReading = LocationReading(
            coordinate: location.coordinate,
            horizontalAccuracy: location.horizontalAccuracy,
            timestamp: location.timestamp,
            isProducedByAccessory: location.sourceInformation?.isProducedByAccessory ?? false,
            isSimulatedBySoftware: location.sourceInformation?.isSimulatedBySoftware ?? false
        )
        applyOnMain {
            self.reading = newReading
            self.lastErrorMessage = nil
            self.syncTargetIfSimulated(newReading)
            self.lockState = self.evaluate(newReading)
            self.syncSoftwareSimulationIfNeeded(newReading)
        }
    }

    func locationManager(_ manager: CLLocationManager,
                         didFailWithError error: Error) {
        let message: String
        if let clError = error as? CLError, clError.code == .denied {
            message = "定位权限被拒绝，请到系统设置里允许本 App 使用定位。"
        } else {
            message = "定位暂时不可用：\(error.localizedDescription)"
        }
        applyOnMain {
            self.lastErrorMessage = message
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        applyOnMain {
            self.authorizationStatus = status
            switch status {
            case .authorizedWhenInUse, .authorizedAlways:
                if self.isMonitoring {
                    manager.startUpdatingLocation()
                }
            case .denied, .restricted:
                self.lastErrorMessage = "定位权限未开启，请到系统设置里允许本 App 使用定位。"
            default:
                break
            }
        }
    }

    /// @Published 属性只在主线程改。CLLocationManager 的回调
    /// 一般就在创建它的 runloop（主线程）上，这里做一层保险。
    private func applyOnMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }
}
