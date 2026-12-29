import Foundation
import Combine
import UIKit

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
    var lastClearedAt: Date?
    var lockedAt: Date?
    /// 最近一次清理的备份目录（可还原）
    var lastBackupPath: String?
    /// 已锁定快照包含的相对路径（解锁时用）
    var lockedRelativePaths: [String] = []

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

final class AppLaunchGuard: ObservableObject {
    @Published private(set) var guarded: [GuardedApp] = []
    @Published private(set) var scannedApps: [TargetApp] = []
    @Published private(set) var isBusy = false
    @Published private(set) var busyLabel = ""
    @Published private(set) var statusMessage: String?
    @Published private(set) var previewBundleID: String?
    @Published private(set) var previewLines: [String] = []

    private static let storageKey = "appLaunchGuard.guarded.v1"
    private let provider = WorseQueryAccess()
    private lazy var cleaner = CacheCleaner(provider: provider)
    private let queue = DispatchQueue(label: "appLaunchGuard.work", qos: .userInitiated)

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([GuardedApp].self, from: data) {
            guarded = decoded
        }
        // 先用上次枚举缓存的容器映射填充可选列表，打开页面不用等扫描。
        if let map = UserDefaults.standard
            .dictionary(forKey: "worseQuery.containerMap.v1") as? [String: String] {
            scannedApps = map.keys.sorted().map { bundleID in
                TargetApp(bundleID: bundleID,
                          displayName: KnownApps.name(forBundleID: bundleID) ?? bundleID,
                          containerUUID: (map[bundleID] as NSString?)?.lastPathComponent)
            }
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
        let backupDir = backupDirectory(for: app.bundleID)
        let manifest = try cleaner.clean(for: app.targetApp, backupDirectory: backupDir)

        var restored = 0
        var lockedPaths = app.lockedRelativePaths
        let snapshotDir = snapshotDirectory(for: app.bundleID)
        if app.lockEnabled,
           FileManager.default.fileExists(
               atPath: snapshotDir.appendingPathComponent("manifest.json").path),
           let snapshotManifest = try? cleaner.loadManifest(from: snapshotDir) {
            try cleaner.restore(manifest: snapshotManifest)
            restored = snapshotManifest.entries.count
            lockedPaths = snapshotManifest.entries.map(\.relativePath)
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
    func performLockSnapshot(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        let snapshotDir = snapshotDirectory(for: app.bundleID)
        try? FileManager.default.removeItem(at: snapshotDir)
        let manifest = try cleaner.snapshot(
            for: app.targetApp, snapshotDirectory: snapshotDir)
        if app.freezeWrites, !manifest.entries.isEmpty {
            _ = try cleaner.lockFilesReadOnly(
                relativePaths: manifest.entries.map(\.relativePath),
                for: app.targetApp)
        }
        return manifest.entries.count
    }

    /// 解锁：解除只读、删除锁定快照，恢复可自由重新获取定位。
    func performUnlock(_ app: GuardedApp) throws -> Int {
        defer { provider.releaseActive() }
        var paths = app.lockedRelativePaths
        if let current = try? cleaner.dryRun(for: app.targetApp) {
            paths = Array(Set(paths + current))
        }
        var handled = 0
        if !paths.isEmpty {
            handled = try cleaner.unlockFiles(
                relativePaths: paths, for: app.targetApp)
        }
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

    func performPreview(_ app: GuardedApp) throws -> [String] {
        defer { provider.releaseActive() }
        return try cleaner.dryRun(for: app.targetApp)
    }

    // MARK: 界面异步封装

    private func run(label: String,
                     work: @escaping () throws -> String,
                     after: (() -> Void)? = nil) {
        guard !isBusy else { return }
        isBusy = true
        busyLabel = label
        statusMessage = nil
        queue.async { [weak self] in
            let message: String
            do {
                message = try work()
            } catch {
                message = "没做成：\(error.localizedDescription)"
            }
            DispatchQueue.main.async {
                self?.isBusy = false
                self?.busyLabel = ""
                self?.statusMessage = message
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
            return "已解锁 \(app.displayName)（处理 \(handled) 个文件，锁定快照已删除）。下次清理并启动会重新获取定位。"
        }
    }

    func restoreBackup(_ app: GuardedApp) {
        run(label: "正在还原 \(app.displayName) 的缓存备份…") { [weak self] in
            guard let self else { return "" }
            let count = try self.performRestoreBackup(app)
            return "已把 \(app.displayName) 的 \(count) 个缓存文件还原到清理前。"
        }
    }

    /// 扫描已装应用（首次可能要几分钟，保持本 App 在前台）。
    func scanApps() {
        run(label: "正在扫描已装应用，首次可能要几分钟，请保持本 App 在前台…") {
            [weak self] in
            guard let self else { return "" }
            let apps = try self.provider.listApps()
            self.provider.releaseActive()
            let named = apps.map { app in
                TargetApp(
                    bundleID: app.bundleID,
                    displayName: KnownApps.name(forBundleID: app.bundleID)
                        ?? app.displayName,
                    containerUUID: app.containerUUID)
            }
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
