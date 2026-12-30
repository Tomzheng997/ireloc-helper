import Foundation
import Combine
import UIKit
import CoreLocation

// MARK: - 指定应用定位缓存守卫
//
// 功能：用户选择指定应用后，可对每个应用单独设置：
// - 启动时清理：点「清理并启动」时先备份并删除该应用的定位缓存及
//   相关信息，再打开该应用，迫使它重新获取定位（拿当前系统定位，
//   即 iReloc 模拟位置）。
// - 锁定定位缓存：应用重新获取定位、写好新缓存并被划掉后，点
//   「锁定当前缓存」把这份缓存快照存档；以后每次清理并启动都会
//   先清旧缓存、再把锁定快照放回去，启动时看到的就是锁定位置。
// - 禁止改写（可选）：把缓存文件设为只读+不可变，应用写不进去。
//   个别应用写缓存失败可能报错，默认关，随时可解锁。
//
// 边界（如实说明，不做假功能）：
// - iOS 不允许一个 App 在后台监听/拦截另一个 App 的启动，也不能
//   强杀别的 App。所以「启动时清理」的真实入口是本 App 的
//   「清理并启动」按钮，或快捷指令里的「清理指定应用定位缓存」
//   动作（可做成桌面图标/自动化）。清理前请先把目标应用划掉，
//   否则它退出时可能把内存里的旧缓存写回。
// - 清理只删疑似定位缓存文件（路径关键词匹配，先预览、先备份、
//   可还原），不动登录态；改不了定位来源标记，也管不了 IP、
//   Wi-Fi、服务器账号历史等旁证。

/// 一个被守卫的指定应用及其设置（持久化到 UserDefaults）。
struct GuardedApp: Identifiable, Codable, Equatable {
    var id: String { bundleID }
    var bundleID: String
    var displayName: String
    /// 启动时清理定位缓存（清理并启动入口生效）
    var clearOnLaunch: Bool = true
    /// 锁定定位缓存快照（清理后放回锁定快照）
    var lockEnabled: Bool = true
    /// 禁止应用改写缓存（只读+不可变，实验性）
    var freezeWrites: Bool = false
    /// 清理并启动、获取到最新定位后自动锁定缓存（不用划掉重开）
    var autoLockAfterClear: Bool = true
    /// 连内容含定位信息的文件一起清（数据库/偏好值/WebKit 存储等，
    /// 不只文件名带 location 的缓存）。风险更高，默认关，先预览。
    var cleanContentMatched: Bool = false
    var lastClearedAt: Date?
    var lockedAt: Date?
    /// 最近一次清理的备份目录（可还原）
    var lastBackupPath: String?
    /// 已锁定快照包含的相对路径（解锁时用）
    var lockedRelativePaths: [String] = []
    /// 隐私模式：强重置该应用（清缓存/偏好/会话/Cookie，会掉登录）。
    /// 与普通定位清理分开，默认关，必须用户在隐私页明确打开。
    var privacyModeEnabled: Bool = false
    /// 隐私重置时连 Documents 一起清（本地文档/下载，默认关）
    var privacyIncludeDocuments: Bool = false
    var privacyLastResetAt: Date?
    /// 最近一次隐私重置的备份目录（可还原）
    var privacyLastBackupPath: String?
    var clearAllLastResetAt: Date?
    /// 最近一次「清除全部数据」的备份目录（可还原）
    var clearAllLastBackupPath: String?

    // 容错解码：以后加新字段，旧版本存的已选应用也不会丢。
    enum CodingKeys: String, CodingKey {
        case bundleID, displayName, clearOnLaunch, lockEnabled, freezeWrites
        case autoLockAfterClear, cleanContentMatched, lastClearedAt, lockedAt, lastBackupPath
        case lockedRelativePaths
        case privacyModeEnabled, privacyIncludeDocuments
        case privacyLastResetAt, privacyLastBackupPath
        case clearAllLastResetAt, clearAllLastBackupPath
    }

    init(bundleID: String, displayName: String,
         clearOnLaunch: Bool = true, lockEnabled: Bool = true,
         freezeWrites: Bool = false, autoLockAfterClear: Bool = true,
         cleanContentMatched: Bool = false,
         lastClearedAt: Date? = nil, lockedAt: Date? = nil,
         lastBackupPath: String? = nil, lockedRelativePaths: [String] = [],
         privacyModeEnabled: Bool = false,
         privacyIncludeDocuments: Bool = false,
         privacyLastResetAt: Date? = nil,
         privacyLastBackupPath: String? = nil,
         clearAllLastResetAt: Date? = nil,
         clearAllLastBackupPath: String? = nil) {
        self.bundleID = bundleID
        self.displayName = displayName
        self.clearOnLaunch = clearOnLaunch
        self.lockEnabled = lockEnabled
        self.freezeWrites = freezeWrites
        self.autoLockAfterClear = autoLockAfterClear
        self.cleanContentMatched = cleanContentMatched
        self.lastClearedAt = lastClearedAt
        self.lockedAt = lockedAt
        self.lastBackupPath = lastBackupPath
        self.lockedRelativePaths = lockedRelativePaths
        self.privacyModeEnabled = privacyModeEnabled
        self.privacyIncludeDocuments = privacyIncludeDocuments
        self.privacyLastResetAt = privacyLastResetAt
        self.privacyLastBackupPath = privacyLastBackupPath
        self.clearAllLastResetAt = clearAllLastResetAt
        self.clearAllLastBackupPath = clearAllLastBackupPath
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        bundleID = try c.decode(String.self, forKey: .bundleID)
        displayName = try c.decode(String.self, forKey: .displayName)
        clearOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .clearOnLaunch) ?? true
        lockEnabled = try c.decodeIfPresent(Bool.self, forKey: .lockEnabled) ?? true
        freezeWrites = try c.decodeIfPresent(Bool.self, forKey: .freezeWrites) ?? false
        autoLockAfterClear = try c.decodeIfPresent(
            Bool.self, forKey: .autoLockAfterClear) ?? true
        cleanContentMatched = try c.decodeIfPresent(
            Bool.self, forKey: .cleanContentMatched) ?? false
        lastClearedAt = try c.decodeIfPresent(Date.self, forKey: .lastClearedAt)
        lockedAt = try c.decodeIfPresent(Date.self, forKey: .lockedAt)
        lastBackupPath = try c.decodeIfPresent(String.self, forKey: .lastBackupPath)
        lockedRelativePaths = try c.decodeIfPresent(
            [String].self, forKey: .lockedRelativePaths) ?? []
        privacyModeEnabled = try c.decodeIfPresent(
            Bool.self, forKey: .privacyModeEnabled) ?? false
        privacyIncludeDocuments = try c.decodeIfPresent(
            Bool.self, forKey: .privacyIncludeDocuments) ?? false
        privacyLastResetAt = try c.decodeIfPresent(
            Date.self, forKey: .privacyLastResetAt)
        privacyLastBackupPath = try c.decodeIfPresent(
            String.self, forKey: .privacyLastBackupPath)
        clearAllLastResetAt = try c.decodeIfPresent(
            Date.self, forKey: .clearAllLastResetAt)
        clearAllLastBackupPath = try c.decodeIfPresent(
            String.self, forKey: .clearAllLastBackupPath)
    }

    var targetApp: TargetApp {
        TargetApp(bundleID: bundleID, displayName: displayName, containerUUID: nil)
    }
}

/// 常用应用预置（免扫描直接选）。bundle ID 为各应用公开标识。
enum KnownApps {
    static let presets: [(name: String, bundleID: String, scheme: String?)] = [
        ("美团", "com.meituan.imeituan", "imeituan://"),
        ("饿了么", "me.ele.ios.eleme", "eleme://"),
        ("淘宝", "com.taobao.taobao4iphone", "taobao://"),
        ("京东", "com.360buy.jdmobile", "openapp.jdmobile://"),
        ("拼多多", "com.xunmeng.pinduoduo", "pinduoduo://"),
        ("滴滴出行", "com.xiaojukeji.didi", "diditaxi://"),
        ("高德地图", "com.autonavi.amap", "iosamap://"),
        ("百度地图", "com.baidu.map", "baidumap://"),
        ("微信", "com.tencent.xin", "weixin://"),
        ("支付宝", "com.alipay.iphoneclient", "alipay://"),
        ("抖音", "com.ss.iphone.ugc.Aweme", "snssdk1128://"),
        ("小红书", "com.xingin.discover", "xhsdiscover://"),
        ("大众点评", "com.dianping.dpscope", "dianping://"),
        ("携程", "ctrip.com", "ctrip://"),
        ("闲鱼", "com.taobao.fleamarket", "fleamarket://"),
        ("QQ", "com.tencent.mqq", "mqq://"),
    ]

    static func name(forBundleID bundleID: String) -> String? {
        presets.first { $0.bundleID == bundleID }?.name
    }

    static func scheme(forBundleID bundleID: String) -> String? {
        presets.first { $0.bundleID == bundleID }?.scheme
    }
}

/// 一条运行日志（持久化，应用页可看可复制）。
struct GuardLogEntry: Codable, Identifiable {
    var id = UUID()
    var date: Date
    var message: String
    var line: String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return "[\(f.string(from: date))] \(message)"
    }
}

final class AppLaunchGuard: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published private(set) var guarded: [GuardedApp] = []
    @Published private(set) var scannedApps: [TargetApp] = []
    @Published private(set) var isBusy = false
    @Published private(set) var busyLabel = ""
    @Published private(set) var statusMessage: String?
    @Published private(set) var logs: [GuardLogEntry] = []
    @Published private(set) var previewBundleID: String?
    @Published private(set) var previewLines: [String] = []
    @Published private(set) var privacyPreviewBundleID: String?
    @Published private(set) var privacyPreviewLines: [String] = []
    @Published private(set) var clearAllPreviewBundleID: String?
    @Published private(set) var clearAllPreviewLines: [String] = []
    /// 待自动锁定的应用（清理并启动后等待它获取最新定位并写缓存）。
    /// 切回本 App 时自动快照锁定，不用重启手机、不用划掉重开目标应用。
    @Published private(set) var pendingAutoLockBundleID: String?
    @Published private(set) var pendingAutoLockSince: Date?
    private var autoLockAttempts = 0
    /// 清理后至少等这么久再自动锁定，给目标应用获取定位+写缓存的时间。
    static let autoLockMinWaitSeconds: TimeInterval = 20

    private static let storageKey = "appLaunchGuard.guarded.v1"
    private static let pendingKey = "appLaunchGuard.pendingAutoLock.v1"
    private static let logsKey = "appLaunchGuard.logs.v1"
    private let provider = WorseQueryAccess()
    private lazy var cleaner = CacheCleaner(provider: provider)
    private lazy var privacyResetter = PrivacyReset(provider: provider)
    private let queue = DispatchQueue(label: "appLaunchGuard.work", qos: .userInitiated)
    /// 后台保活定位：待自动锁定期间靠后台定位更新让本 App 不被系统
    /// 挂起，这样不用切回本 App 也能在后台等目标应用写好最新缓存
    /// 并自动锁定。锁定完成/取消后立即停，不长期耗电。
    /// 前提：定位权限为「始终」且 Info.plist 有 location 后台模式
    /// （已声明）。只有「使用期间」权限时后台会被挂起，退回
    /// 切回本 App 时自动锁定的兜底路径。
    private let keepAliveManager = CLLocationManager()
    private var autoLockTimer: DispatchSourceTimer?
    @Published private(set) var locationAuthorization: CLAuthorizationStatus = .notDetermined
    var canLockInBackground: Bool { locationAuthorization == .authorizedAlways }

    override init() {
        super.init()
        keepAliveManager.delegate = self
        locationAuthorization = keepAliveManager.authorizationStatus
        provider.onLog = { [weak self] message in self?.log(message) }
        if let data = UserDefaults.standard.data(forKey: Self.logsKey),
           let decoded = try? JSONDecoder().decode([GuardLogEntry].self, from: data) {
            logs = decoded
        }
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([GuardedApp].self, from: data) {
            guarded = decoded
        }
        if let pending = UserDefaults.standard
            .dictionary(forKey: Self.pendingKey),
           let bundleID = pending["bundleID"] as? String,
           let since = pending["since"] as? Date {
            pendingAutoLockBundleID = bundleID
            pendingAutoLockSince = since
        }
        if pendingAutoLockBundleID != nil {
            startBackgroundKeepAlive(requestAlways: false)
        }
        // 先用上次枚举缓存的容器映射填充可选列表，打开页面不用等扫描。
        if let map = UserDefaults.standard
            .dictionary(forKey: "worseQuery.containerMap.v1") as? [String: String] {
            let names = appNamesFromLaunchServices() ?? [:]
            scannedApps = map.keys.map { bundleID in
                TargetApp(bundleID: bundleID,
                          displayName: KnownApps.name(forBundleID: bundleID)
                              ?? names[bundleID] ?? bundleID,
                          containerUUID: (map[bundleID] as NSString?)?.lastPathComponent)
            }.sorted { $0.displayName < $1.displayName }
        }
    }

    // MARK: 日志与自检

    func log(_ message: String) {
        let append = { [weak self] in
            guard let self else { return }
            self.logs.append(GuardLogEntry(date: Date(), message: message))
            if self.logs.count > 300 {
                self.logs.removeFirst(self.logs.count - 300)
            }
            if let data = try? JSONEncoder().encode(self.logs) {
                UserDefaults.standard.set(data, forKey: Self.logsKey)
            }
        }
        if Thread.isMainThread { append() }
        else { DispatchQueue.main.async(execute: append) }
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Self.logsKey)
        log("日志已清空")
    }

    var logsText: String { logs.map(\.line).joined(separator: "\n") }

    /// 一键自检：把生效前提逐项写进日志，卡在哪一目了然。
    func runSelfCheck() {
        let version = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(
            forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        log("—— 自检开始 ——")
        log("辅助 App 版本 \(version)（\(build)），系统 \(os)")
        log("本 App bundle ID：\(Bundle.main.bundleIdentifier ?? "未知")")
        let altGroups = Bundle.main.object(
            forInfoDictionaryKey: "ALTAppGroups") as? [String] ?? []
        log("Info.plist ALTAppGroups：\(altGroups.isEmpty ? "无" : altGroups.joined(separator: ", "))")
        let profileGroups = WorseQueryAccess.profileEntitlementGroups()
        log("描述文件授予的 App Group：\(profileGroups.isEmpty ? "无（签名时被关掉了）" : profileGroups.joined(separator: ", "))")
        log("候选组 ID：\(provider.appGroupCandidates.joined(separator: ", "))")
        if provider.hasAppGroupContainer {
            log("✅ App Group 容器存在（\(provider.effectiveAppGroup)），worse_query 路线前提满足")
        } else {
            log("❌ App Group 容器不存在：清理/预览/锁定都够不到别的应用。重装时在 AltLoad 的 Entitlements 里只开 App Groups（应用组）这一项，其他保持关闭，再覆盖安装")
        }
        log(provider.probeEscape())
        log("定位权限：\(authorizationText)（后台自动锁定需要「始终」）")
        log("已选应用 \(guarded.count) 个：\(guarded.map(\.displayName).joined(separator: "、"))")
        log("容器映射缓存 \(scannedApps.count) 个应用")
        if let pending = pendingAutoLockBundleID {
            log("待自动锁定：\(pending)")
        }
        log("—— 自检结束 ——")
        statusMessage = provider.hasAppGroupContainer
            ? "自检完成：详情看下方日志，能否清理以“数据容器父目录”探针结果为准。"
            : "自检完成：App Group 容器不存在，这就是没生效的原因。重装时只开 App Groups 这一项权限，详情看下方日志。"
    }

    private var authorizationText: String {
        switch locationAuthorization {
        case .authorizedAlways: return "始终"
        case .authorizedWhenInUse: return "使用期间"
        case .denied: return "已拒绝"
        case .restricted: return "受限制"
        case .notDetermined: return "未决定"
        @unknown default: return "未知"
        }
    }

    // MARK: 列表增删与设置

    func add(bundleID: String, displayName: String) {
        let id = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !guarded.contains(where: { $0.bundleID == id }) else { return }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guarded.append(GuardedApp(
            bundleID: id,
            displayName: name.isEmpty ? (KnownApps.name(forBundleID: id) ?? id) : name
        ))
        save()
    }

    func remove(_ app: GuardedApp) {
        guarded.removeAll { $0.bundleID == app.bundleID }
        save()
    }

    func update(_ app: GuardedApp) {
        guard let index = guarded.firstIndex(where: { $0.bundleID == app.bundleID })
        else { return }
        guarded[index] = app
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(guarded) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    private func mutate(bundleID: String, _ change: (inout GuardedApp) -> Void) {
        guard let index = guarded.firstIndex(where: { $0.bundleID == bundleID })
        else { return }
        change(&guarded[index])
        save()
    }

    // MARK: 目录

    private func documentsURL() -> URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private func backupDirectory(for bundleID: String) -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        return documentsURL()
            .appendingPathComponent("Backups", isDirectory: true)
            .appendingPathComponent("\(bundleID)-\(stamp)", isDirectory: true)
    }

    private func privacyBackupDirectory(for bundleID: String) -> URL {
        strongResetBackupDirectory(prefix: "privacy", for: bundleID)
    }

    private func clearAllBackupDirectory(for bundleID: String) -> URL {
        strongResetBackupDirectory(prefix: "clearall", for: bundleID)
    }

    private func strongResetBackupDirectory(prefix: String,
                                            for bundleID: String) -> URL {
        let stamp = Int(Date().timeIntervalSince1970)
        return documentsURL()
            .appendingPathComponent("Backups", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(bundleID)-\(stamp)",
                                    isDirectory: true)
    }

    private func snapshotDirectory(for bundleID: String) -> URL {
        documentsURL()
            .appendingPathComponent("LockedCache", isDirectory: true)
            .appendingPathComponent(bundleID, isDirectory: true)
    }

    // MARK: 同步核心（快捷指令动作也走这里；勿在主线程跑扫描类操作）

    struct ClearResult {
        var deletedCount: Int
        var backupPath: String
        var restoredLockedCount: Int
        var frozenCount: Int
    }

    /// 清理定位缓存：备份后删除；若已锁定快照且开启锁定，再把锁定
    /// 快照放回去；若开启禁止改写，最后把相关文件设只读。
    func performClear(_ app: GuardedApp) throws -> ClearResult {
        defer { provider.releaseActive() }
        cleaner.contentScanEnabled = app.cleanContentMatched
        let backupDir = backupDirectory(for: app.bundleID)
        let manifest = try cleaner.clean(for: app.targetApp, backupDirectory: backupDir)

        var restored = 0
        var lockedPaths = app.lockedRelativePaths
        let snapshotDir = snapshotDirectory(for: app.bundleID)
        if app.lockEnabled,
           FileManager.default.fileExists(
               atPath: snapshotDir.appendingPathComponent("manifest.json").path),
           let snapshotManifest = try? cleaner.loadManifest(from: snapshotDir) {
            // 放回锁定快照必须跳过登录态/会话类文件：旧版本拍下的快照
            // 里混着 Cookie/会话文件，放回去会覆盖当前登录态导致掉登录
            try cleaner.restore(manifest: snapshotManifest, skipProtected: true)
            let safePaths = snapshotManifest.entries
                .map(\.relativePath)
                .filter { !CacheCleaner.isProtectedPath(
                    $0, fragments: cleaner.protectedPathFragments) }
            restored = safePaths.count
            lockedPaths = safePaths
        }

        var frozen = 0
        if app.freezeWrites {
            let paths = Array(Set(manifest.entries.map(\.relativePath) + lockedPaths))
            if !paths.isEmpty {
                frozen = try cleaner.lockFilesReadOnly(
                    relativePaths: paths, for: app.targetApp)
            }
        }
        return ClearResult(
            deletedCount: manifest.entries.count,
            backupPath: backupDir.path,
            restoredLockedCount: restored,
            frozenCount: frozen
        )
    }

    /// 锁定当前定位缓存：快照存档；开启禁止改写时同时冻结原件。
    func performLockSnapshot(_ app: GuardedApp,
                             freeze: Bool? = nil) throws -> Int {
        defer { provider.releaseActive() }
        cleaner.contentScanEnabled = app.cleanContentMatched
        let snapshotDir = snapshotDirectory(for: app.bundleID)
        try? FileManager.default.removeItem(at: snapshotDir)
        let manifest = try cleaner.snapshot(
            for: app.targetApp, snapshotDirectory: snapshotDir)
        if (freeze ?? app.freezeWrites), !manifest.entries.isEmpty {
            _ = try cleaner.lockFilesReadOnly(
                relativePaths: manifest.entries.map(\.relativePath),
                for: app.targetApp)
        }
        return manifest.entries.count
    }

    /// 解锁：解除只读、删除锁定快照，恢复可自由重新获取定位。
    /// 0.3.13 起同时扫全容器解除所有 uchg / 只读标志——旧版本可能
    /// 把登录态文件也锁了，只按候选名单解锁会漏掉它们。
    func performUnlock(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        cleaner.contentScanEnabled = true
        var paths = app.lockedRelativePaths
        if let current = try? cleaner.dryRun(for: app.targetApp) {
            paths = Array(Set(paths + current))
        }
        var handled = 0
        if !paths.isEmpty {
            handled = try cleaner.unlockFiles(
                relativePaths: paths, for: app.targetApp)
        }
        // 兜底：全容器解除只读/不可变，覆盖名单外的误锁文件
        handled = max(handled, (try? cleaner.unlockEverything(for: app.targetApp)) ?? 0)
        try? FileManager.default.removeItem(
            at: snapshotDirectory(for: app.bundleID))
        return handled
    }

    func performRestoreBackup(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        guard let path = app.lastBackupPath else { return 0 }
        let manifest = try cleaner.loadManifest(
            from: URL(fileURLWithPath: path, isDirectory: true))
        try cleaner.restore(manifest: manifest)
        return manifest.entries.count
    }


    // MARK: 隐私模式强重置（与普通定位清理分开，会掉登录）

    func performPrivacyPreview(_ app: GuardedApp) throws -> PrivacyPreview {
        defer { provider.releaseActive() }
        return try privacyResetter.preview(
            for: app.targetApp,
            includeDocuments: app.privacyIncludeDocuments)
    }

    func performClearAllPreview(_ app: GuardedApp) throws -> PrivacyPreview {
        defer { provider.releaseActive() }
        return try privacyResetter.preview(
            for: app.targetApp,
            includeDocuments: true,
            clearAll: true)
    }

    /// 强重置（隐私重置 / 清除全部数据共用）：先处理锁定状态，
    /// 再备份后删除。若该应用有锁定快照或只读锁定，先走
    /// performUnlock 解锁并删除锁定快照——否则只读文件删不掉，
    /// 且下次「清理并启动」会把旧锁定缓存放回去，污染新环境。
    /// 返回 (重置结果, 是否先解锁过)。
    func performPrivacyReset(_ app: GuardedApp, clearAll: Bool = false)
        throws -> (result: PrivacyResetResult, didUnlock: Bool) {
        let snapshotManifest = snapshotDirectory(for: app.bundleID)
            .appendingPathComponent("manifest.json")
        let hasLock = app.lockedAt != nil
            || app.freezeWrites
            || !app.lockedRelativePaths.isEmpty
            || FileManager.default.fileExists(atPath: snapshotManifest.path)
        if hasLock {
            _ = try performUnlock(app)
        }
        defer { provider.releaseActive() }
        let result = try privacyResetter.reset(
            for: app.targetApp,
            includeDocuments: clearAll ? true : app.privacyIncludeDocuments,
            backupDirectory: clearAll
                ? clearAllBackupDirectory(for: app.bundleID)
                : privacyBackupDirectory(for: app.bundleID),
            clearAll: clearAll)
        return (result, hasLock)
    }

    func performRestorePrivacyBackup(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        guard let path = app.privacyLastBackupPath else { return 0 }
        let manifest = try cleaner.loadManifest(
            from: URL(fileURLWithPath: path, isDirectory: true))
        return try privacyResetter.restore(manifest: manifest,
                                           for: app.targetApp)
    }

    func performRestoreClearAllBackup(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        guard let path = app.clearAllLastBackupPath else { return 0 }
        let manifest = try cleaner.loadManifest(
            from: URL(fileURLWithPath: path, isDirectory: true))
        return try privacyResetter.restore(manifest: manifest,
                                           for: app.targetApp)
    }

    func performPreview(_ app: GuardedApp) throws -> [String] {
        defer { provider.releaseActive() }
        return try cleaner.dryRunDetailed(for: app.targetApp).map {
            "\($0.relativePath)（\($0.reason)）"
        }
    }

    // MARK: 界面异步封装

    private func run(label: String,
                     work: @escaping () throws -> String,
                     after: (() -> Void)? = nil) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = label
        statusMessage = nil
        log(label)
        queue.async { [weak self] in
            let message: String
            do {
                message = try work()
            } catch {
                if error.localizedDescription.contains("App Group") {
                    message = "没做成：App Group 容器不存在，够不到别的应用。重装时在 AltLoad 的 Entitlements 里只开 App Groups（应用组）这一项，其他保持关闭，再覆盖安装。点「一键自检」看日志详情。"
                } else {
                    message = "没做成：\(error.localizedDescription)"
                }
            }
            DispatchQueue.main.async {
                self?.isBusy = false
                self?.busyLabel = ""
                self?.statusMessage = message
                self?.log(message)
                after?()
            }
        }
    }

    func preview(_ app: GuardedApp) {
        run(label: "正在预览 \(app.displayName) 的定位缓存…") { [weak self] in
            guard let self else { return "" }
            let lines = try self.performPreview(app)
            DispatchQueue.main.async {
                self.previewBundleID = app.bundleID
                self.previewLines = lines
            }
            return lines.isEmpty
                ? "\(app.displayName) 没找到疑似定位缓存文件。"
                : "\(app.displayName) 有 \(lines.count) 个疑似定位缓存文件，列表在下方。"
        }
    }

    /// 清理并启动：先清（或清后放回锁定快照），再打开目标应用。
    func clearAndLaunch(_ app: GuardedApp) {
        var launchAfter = false
        run(label: "正在清理 \(app.displayName) 的定位缓存…") { [weak self] in
            guard let self else { return "" }
            var resultText: String
            if app.clearOnLaunch {
                let result = try self.performClear(app)
                DispatchQueue.main.async {
                    self.mutate(bundleID: app.bundleID) {
                        $0.lastClearedAt = Date()
                        $0.lastBackupPath = result.backupPath
                    }
                }
                resultText = "已清理 \(result.deletedCount) 个定位缓存文件（已备份，可还原）。"
                if result.restoredLockedCount > 0 {
                    resultText += "已放回锁定缓存 \(result.restoredLockedCount) 个文件，启动后看到的是锁定位置。"
                } else if app.lockEnabled && app.autoLockAfterClear {
                    DispatchQueue.main.async {
                        self.setPendingAutoLock(bundleID: app.bundleID)
                    }
                    resultText += "它打开后会重新获取最新定位；本 App 会在后台等它写好缓存并自动锁定，你不用切回来、不用重启、不用划掉重开。"
                } else {
                    resultText += "启动后它会重新获取当前定位。"
                }
                if result.frozenCount > 0 {
                    resultText += "已禁止改写 \(result.frozenCount) 个缓存文件。"
                }
            } else {
                resultText = "\(app.displayName) 的「启动时清理」是关的，这次只启动不清理。"
            }
            launchAfter = true
            return resultText
        } after: { [weak self] in
            guard launchAfter else { return }
            self?.launch(app)
        }
    }

    func lockSnapshot(_ app: GuardedApp) {
        run(label: "正在锁定 \(app.displayName) 当前的定位缓存…") { [weak self] in
            guard let self else { return "" }
            let count = try self.performLockSnapshot(app)
            let paths = (try? self.cleaner.loadManifest(
                from: self.snapshotDirectory(for: app.bundleID)))?
                .entries.map(\.relativePath) ?? []
            DispatchQueue.main.async {
                self.mutate(bundleID: app.bundleID) {
                    $0.lockedAt = Date()
                    $0.lockEnabled = true
                    $0.lockedRelativePaths = paths
                }
            }
            return count == 0
                ? "\(app.displayName) 当前没有疑似定位缓存文件可锁定。先清理并启动、让它重新获取定位，划掉后再来锁定。"
                : "已锁定 \(app.displayName) 的定位缓存（\(count) 个文件）。以后清理并启动会放回这份锁定缓存。"
        }
    }

    func unlock(_ app: GuardedApp) {
        run(label: "正在解锁 \(app.displayName)…") { [weak self] in
            guard let self else { return "" }
            let handled = try self.performUnlock(app)
            DispatchQueue.main.async {
                self.mutate(bundleID: app.bundleID) {
                    $0.lockedAt = nil
                    $0.lockedRelativePaths = []
                }
            }
            return "已解锁 \(app.displayName)（处理 \(handled) 个文件，含登录态文件的只读锁，锁定快照已删除）。下次清理并启动会重新获取定位。"
        }
    }

    func restoreBackup(_ app: GuardedApp) {
        run(label: "正在还原 \(app.displayName) 的缓存备份…") { [weak self] in
            guard let self else { return "" }
            let count = try self.performRestoreBackup(app)
            return "已把 \(app.displayName) 的 \(count) 个缓存文件还原到清理前。"
        }
    }

    // MARK: 自动锁定最新缓存（不用重启、不用划掉重开）

    private func setPendingAutoLock(bundleID: String) {
        pendingAutoLockBundleID = bundleID
        pendingAutoLockSince = Date()
        autoLockAttempts = 0
        UserDefaults.standard.set(
            ["bundleID": bundleID, "since": Date()] as [String: Any],
            forKey: Self.pendingKey)
        startBackgroundKeepAlive(requestAlways: true)
    }

    /// 开后台定位保活 + 定时检查。requestAlways 为 true 时（用户刚点
    /// 清理并启动、前台操作）顺带申请「始终」定位权限；系统可能
    /// 稍后才弹窗，用户在设置里改成「始终」也一样生效。
    private func startBackgroundKeepAlive(requestAlways: Bool) {
        keepAliveManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        keepAliveManager.distanceFilter = kCLDistanceFilterNone
        keepAliveManager.pausesLocationUpdatesAutomatically = false
        keepAliveManager.allowsBackgroundLocationUpdates = true
        keepAliveManager.showsBackgroundLocationIndicator = true
        locationAuthorization = keepAliveManager.authorizationStatus
        provider.onLog = { [weak self] message in self?.log(message) }
        if let data = UserDefaults.standard.data(forKey: Self.logsKey),
           let decoded = try? JSONDecoder().decode([GuardLogEntry].self, from: data) {
            logs = decoded
        }
        if requestAlways,
           locationAuthorization == .notDetermined
            || locationAuthorization == .authorizedWhenInUse {
            keepAliveManager.requestAlwaysAuthorization()
        }
        keepAliveManager.startUpdatingLocation()
        autoLockTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            self?.checkPendingAutoLock()
        }
        timer.resume()
        autoLockTimer = timer
    }

    private func stopBackgroundKeepAlive() {
        autoLockTimer?.cancel()
        autoLockTimer = nil
        keepAliveManager.stopUpdatingLocation()
    }

    // CLLocationManagerDelegate：读数本身不用，更新事件就是保活心跳。
    func locationManager(_ manager: CLLocationManager,
                         didUpdateLocations locations: [CLLocation]) {}

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        locationAuthorization = manager.authorizationStatus
    }

    func cancelPendingAutoLock() {
        pendingAutoLockBundleID = nil
        pendingAutoLockSince = nil
        autoLockAttempts = 0
        UserDefaults.standard.removeObject(forKey: Self.pendingKey)
        stopBackgroundKeepAlive()
    }

    /// 切回本 App / 停留在应用页时调用：等待时间够了就自动把目标
    /// 应用刚写好的最新定位缓存快照锁定。目标应用还在后台运行也
    /// 没关系，快照只是复制文件；禁止改写的冻结不在这一步做，
    /// 等下次清理并启动时再冻结，避免它正运行时写缓存报错。
    /// 快照为空（它还没写缓存）时保留待锁定，稍后自动重试，
    /// 最多试 6 次，之后提示手动锁定。
    func checkPendingAutoLock(force: Bool = false) {
        guard !isBusy,
              let bundleID = pendingAutoLockBundleID,
              let since = pendingAutoLockSince,
              let app = guarded.first(where: { $0.bundleID == bundleID })
        else { return }
        let waited = Date().timeIntervalSince(since)
        guard force || waited >= Self.autoLockMinWaitSeconds else { return }
        if autoLockAttempts >= 6 {
            cancelPendingAutoLock()
            statusMessage = "\(app.displayName) 自动锁定多次没成功，先停了。确认它位置对了之后，点「锁定当前缓存」手动锁一次。"
            return
        }
        autoLockAttempts += 1
        let attempt = autoLockAttempts
        run(label: "正在自动锁定 \(app.displayName) 的最新定位缓存…") {
            [weak self] in
            guard let self else { return "" }
            let count = try self.performLockSnapshot(app, freeze: false)
            if count == 0 {
                if attempt >= 6 {
                    DispatchQueue.main.async { self.cancelPendingAutoLock() }
                    return "\(app.displayName) 一直没写出可锁定的定位缓存文件，自动锁定先停了。你确认它位置对了之后，点「锁定当前缓存」手动锁一次。"
                }
                return "\(app.displayName) 还没把最新定位写进缓存，稍等一会儿切回来会自动再试（第 \(attempt) 次）。"
            }
            let paths = (try? self.cleaner.loadManifest(
                from: self.snapshotDirectory(for: app.bundleID)))?
                .entries.map(\.relativePath) ?? []
            DispatchQueue.main.async {
                self.mutate(bundleID: app.bundleID) {
                    $0.lockedAt = Date()
                    $0.lockEnabled = true
                    $0.lockedRelativePaths = paths
                }
                self.cancelPendingAutoLock()
            }
            return "已在后台自动锁定 \(app.displayName) 获取到的最新定位缓存（\(count) 个文件），不用切回本 App、不用重启。以后每次清理并启动都会放回这份锁定缓存。"
        }
    }


    // MARK: 隐私模式界面封装

    func previewPrivacyReset(_ app: GuardedApp) {
        run(label: "正在预览 \(app.displayName) 隐私重置将清的内容…") {
            [weak self] in
            guard let self else { return "" }
            let preview = try self.performPrivacyPreview(app)
            DispatchQueue.main.async {
                self.privacyPreviewBundleID = app.bundleID
                self.privacyPreviewLines = preview.lines
            }
            return preview.totalCount == 0
                ? "\(app.displayName) 隐私重置范围内没有可清的文件（跳过 \(preview.skippedCount) 个）。"
                : "\(app.displayName) 隐私重置将清 \(preview.totalCount) 个文件、约 \(PrivacyReset.formatBytes(preview.totalBytes))，含登录态和 Cookie，会退出登录。分组统计在下方，确认后再点「隐私重置并启动」。"
        }
    }

    /// 隐私重置并启动：强重置后打开目标应用。它会像刚装上一样
    /// 重新开始（掉登录、清 Cookie/会话），但 IDFV、钥匙串、
    /// DeviceCheck/App Attest、机型等系统层标识清不掉，
    /// 不等于换了新手机。重置前请先把目标应用从后台划掉。
    func privacyResetAndLaunch(_ app: GuardedApp) {
        guard app.privacyModeEnabled else {
            statusMessage = "\(app.displayName) 的隐私模式开关还没打开。先在隐私页打开开关，再点重置，避免误触强清。"
            return
        }
        var launchAfter = false
        run(label: "正在隐私重置 \(app.displayName)（先备份再强清）…") {
            [weak self] in
            guard let self else { return "" }
            let (result, didUnlock) = try self.performPrivacyReset(app)
            DispatchQueue.main.async {
                self.mutate(bundleID: app.bundleID) {
                    $0.privacyLastResetAt = Date()
                    $0.privacyLastBackupPath = result.backupPath
                    if didUnlock {
                        $0.lockedAt = nil
                        $0.lockedRelativePaths = []
                    }
                }
            }
            var text = "已隐私重置 \(app.displayName)：清了 \(result.deletedCount) 个文件、约 \(PrivacyReset.formatBytes(result.deletedBytes))，登录态和 Cookie 已清，打开后需要重新登录。备份在 \(result.backupPath)，可在隐私页还原。"
            if result.skippedCount > 0 {
                text += "跳过 \(result.skippedCount) 个文件（符号链接/超大/元数据等），不是绝对干净。"
            }
            if result.failedCount > 0 {
                text += "\(result.failedCount) 个文件没删掉，可先划掉该应用再试一次，或用备份还原。"
            }
            if didUnlock {
                text += "重置前已先解锁并删除旧的锁定缓存快照，避免旧缓存放回污染新环境；定位锁定需要重新获取后再锁。"
            }
            if !app.privacyIncludeDocuments {
                text += "Documents 没清，本地文档和下载还在。"
            }
            text += "提醒：IDFV、钥匙串、DeviceCheck/App Attest、机型系统版本清不掉，这不等于换了新手机。"
            launchAfter = true
            return text
        } after: { [weak self] in
            guard launchAfter else { return }
            self?.launch(app)
        }
    }

    func restorePrivacyBackup(_ app: GuardedApp) {
        run(label: "正在还原 \(app.displayName) 的隐私备份…") {
            [weak self] in
            guard let self else { return "" }
            let count = try self.performRestorePrivacyBackup(app)
            return "已把 \(app.displayName) 隐私重置前的 \(count) 个文件还原回去（含当时的登录态和 Cookie）。先划掉该应用再打开，还原才完整。"
        }
    }


    func previewClearAllData(_ app: GuardedApp) {
        run(label: "正在预览 \(app.displayName) 全部数据…") {
            [weak self] in
            guard let self else { return "" }
            let preview = try self.performClearAllPreview(app)
            DispatchQueue.main.async {
                self.clearAllPreviewBundleID = app.bundleID
                self.clearAllPreviewLines = preview.lines
            }
            return preview.totalCount == 0
                ? "\(app.displayName) 容器内没有可清的文件（跳过 \(preview.skippedCount) 个）。"
                : "\(app.displayName) 清除全部数据将清 \(preview.totalCount) 个文件、约 \(PrivacyReset.formatBytes(preview.totalBytes))，含文档、下载、数据库和设置，会退出登录，接近刚安装。按顶层目录分组在下方，确认后再点「清除全部数据并启动」。"
        }
    }

    /// 清除全部数据并启动：容器内全部普通文件先备份后删，
    /// 只保留容器元数据和空目录，接近刚安装。与安卓的差别：
    /// iOS 系统权限（TCC）、钥匙串、IDFV、DeviceCheck 不在
    /// 容器里，清不掉，权限弹窗可能不会重新出现。
    /// 清除前请先把目标应用从后台划掉。
    func clearAllDataAndLaunch(_ app: GuardedApp) {
        var launchAfter = false
        run(label: "正在清除 \(app.displayName) 全部数据（先备份再全清）…") {
            [weak self] in
            guard let self else { return "" }
            let (result, didUnlock) = try self.performPrivacyReset(
                app, clearAll: true)
            DispatchQueue.main.async {
                self.mutate(bundleID: app.bundleID) {
                    $0.clearAllLastResetAt = Date()
                    $0.clearAllLastBackupPath = result.backupPath
                    if didUnlock {
                        $0.lockedAt = nil
                        $0.lockedRelativePaths = []
                    }
                }
            }
            var text = "已清除 \(app.displayName) 全部数据：清了 \(result.deletedCount) 个文件、约 \(PrivacyReset.formatBytes(result.deletedBytes))，只保留容器元数据和空目录，接近刚安装，打开后需要重新登录、重新设置。备份在 \(result.backupPath)，可在隐私页还原。"
            if result.skippedCount > 0 {
                text += "跳过 \(result.skippedCount) 个文件（符号链接/超过 256 MiB/容器元数据等），不是绝对清干净。"
            }
            if result.failedCount > 0 {
                text += "\(result.failedCount) 个文件没删掉，可先划掉该应用再试一次，或用备份还原。"
            }
            if didUnlock {
                text += "清除前已先解锁并删除旧的锁定缓存快照，避免旧缓存放回污染；定位锁定需要重新获取后再锁。"
            }
            text += "与安卓的差别：定位/相册等系统权限、钥匙串、IDFV、DeviceCheck 不在容器里，清不掉，权限弹窗可能不会重新出现。"
            launchAfter = true
            return text
        } after: { [weak self] in
            guard launchAfter else { return }
            self?.launch(app)
        }
    }

    func restoreClearAllBackup(_ app: GuardedApp) {
        run(label: "正在还原 \(app.displayName) 清除全部数据前的备份…") {
            [weak self] in
            guard let self else { return "" }
            let count = try self.performRestoreClearAllBackup(app)
            return "已把 \(app.displayName) 清除全部数据前的 \(count) 个文件还原回去（含当时的登录态、文档和设置）。先划掉该应用再打开，还原才完整。"
        }
    }

    /// 扫描已装应用（首次可能要几分钟，保持本 App 在前台）。
    func scanApps() {
        run(label: "正在扫描已装应用，首次可能要几分钟，请保持本 App 在前台…") {
            [weak self] in
            guard let self else { return "" }
            let apps = try self.provider.listApps()
            self.provider.releaseActive()
            let names = appNamesFromLaunchServices() ?? [:]
            let named = apps.map { app in
                TargetApp(
                    bundleID: app.bundleID,
                    displayName: KnownApps.name(forBundleID: app.bundleID)
                        ?? names[app.bundleID] ?? app.displayName,
                    containerUUID: app.containerUUID)
            }.sorted { $0.displayName < $1.displayName }
            DispatchQueue.main.async { self.scannedApps = named }
            return "扫描完成，找到 \(named.count) 个应用，点加号就能选为指定应用。"
        }
    }

    // MARK: 启动目标应用

    /// 先试已知 URL Scheme；没有的走系统应用工作区按 bundle ID 打开；
    /// 都不行就如实提示点桌面图标（缓存已经清好，点开同样重新获取）。
    func launch(_ app: GuardedApp) {
        if let scheme = KnownApps.scheme(forBundleID: app.bundleID),
           let url = URL(string: scheme) {
            UIApplication.shared.open(url, options: [:]) { [weak self] success in
                if !success {
                    DispatchQueue.main.async {
                        if self?.openByBundleID(app.bundleID) != true {
                            self?.statusMessage =
                                "缓存已处理好，但没能自动打开 \(app.displayName)，请点桌面图标打开它，效果一样。"
                        }
                    }
                }
            }
            return
        }
        if !openByBundleID(app.bundleID) {
            statusMessage =
                "缓存已处理好，请点桌面图标打开 \(app.displayName)，它会重新获取定位。"
        }
    }

    /// 经 LSApplicationWorkspace 按 bundle ID 打开应用（侧载环境可用性
    /// 以真机为准；失败返回 false，由上层提示手动打开，不假装成功）。
    private func openByBundleID(_ bundleID: String) -> Bool {
        guard let workspaceClass = NSClassFromString("LSApplicationWorkspace")
                as? NSObject.Type,
              let workspace = workspaceClass
                .perform(NSSelectorFromString("defaultWorkspace"))?
                .takeUnretainedValue() as? NSObject else {
            return false
        }
        let selector = NSSelectorFromString("openApplicationWithBundleID:")
        guard workspace.responds(to: selector) else { return false }
        _ = workspace.perform(selector, with: bundleID)
        return true
    }
}
