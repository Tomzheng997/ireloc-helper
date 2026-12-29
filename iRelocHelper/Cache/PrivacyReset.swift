import Foundation
import Darwin

// MARK: - 隐私模式强重置 / 清除全部数据（与普通定位清理完全分开）
//
// 用途：用户明确要求时，把目标 App 容器内的缓存/偏好/会话/Cookie
// 等文件整体清掉，让它尽量像刚装上一样重新开始，用于隐私保护。
//
// 与普通定位清理（CacheCleaner）的区别，刻意为之：
// - 普通清理只删疑似定位缓存，登录态/Cookie/会话一律受保护，
//   0.3.13 的护栏（protectedPathFragments 等）在这里不适用，
//   本模块也绝不修改那些护栏。
// - 隐私重置会退出登录、清 Cookie/会话，这是用户要的效果，
//   界面必须二次确认并明说。
//
// 边界（如实说明，不宣称等于新手机）：
// - 两档共用同一套先备份后删机制：隐私重置清缓存/偏好/会话
//   （Documents 可选）；清除全部数据清容器内全部普通文件，
//   接近刚安装，但 iOS 的系统权限（TCC）、钥匙串、IDFV、
//   DeviceCheck 不在容器里，清全部数据也清不掉，与安卓
//   「清除存储」不完全一致，权限弹窗可能不会重新出现。
// - 只删目标 App 数据容器内的普通文件。IDFV、钥匙串、
//   DeviceCheck / App Attest、机型与系统版本等系统接口层标识
//   清不掉；账号、IP、Wi-Fi 等旁证也不在本模块范围。
// - 空目录保留（只删文件），容器根与容器元数据文件永不删除。
// - 先全部备份（manifest.json 复用 BackupManifest 格式）成功
//   才开始删；任一备份失败一个都不删，可按 manifest 还原。

enum PrivacyResetError: Error, LocalizedError {
    case backupAlreadyExists(path: String)
    case insufficientSpace(neededBytes: Int64, freeBytes: Int64)
    case pathOutsideContainer(path: String)
    case backupMissing(path: String)
    case backupFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .backupAlreadyExists(let path):
            return "备份目录已有清单，拒绝覆盖：\(path)"
        case .insufficientSpace(let needed, let free):
            return "备份空间不足：需要约 \(PrivacyReset.formatBytes(needed))，"
                + "可用约 \(PrivacyReset.formatBytes(free))。一个文件都没删。"
                + "先清理手机空间，或关掉「连 Documents 一起清」再试。"
        case .pathOutsideContainer(let path):
            return "路径不在目标容器内，拒绝操作：\(path)"
        case .backupMissing(let path):
            return "备份文件不存在，无法还原：\(path)"
        case .backupFailed(let path, let reason):
            return "备份失败（\(path)：\(reason)），一个文件都没删。"
        }
    }
}

/// 隐私重置预览：只统计不删除。跳过的文件如实计数，不假装清干净。
struct PrivacyPreview {
    struct Group {
        var root: String
        var fileCount: Int
        var totalBytes: Int64
    }
    var groups: [Group]
    var totalCount: Int
    var totalBytes: Int64
    /// 跳过的文件数（符号链接、超大文件、容器元数据、读不到等）
    var skippedCount: Int
    var skippedBytes: Int64
    var includeDocuments: Bool
    /// true = 清除全部数据（容器全清），false = 隐私重置
    var clearAll: Bool = false

    var lines: [String] {
        var result: [String] = []
        for group in groups {
            result.append(
                "\(group.root)：\(group.fileCount) 个文件，"
                + PrivacyReset.formatBytes(group.totalBytes))
        }
        result.append(
            "合计将清 \(totalCount) 个文件，"
            + PrivacyReset.formatBytes(totalBytes)
            + (clearAll
               ? "（容器全部数据：登录态、文档、下载、数据库、设置全清，接近刚安装）"
               : "（含登录态、Cookie、会话，会退出登录）"))
        if skippedCount > 0 {
            result.append(
                "跳过 \(skippedCount) 个文件（约 "
                + PrivacyReset.formatBytes(skippedBytes)
                + "）：符号链接、超过单文件上限、容器元数据或读不到的"
                + "文件不会删，清完也不是绝对干净。")
        }
        if clearAll {
            result.append("只保留容器元数据和空目录结构。系统权限（定位/相册等 TCC）、钥匙串、IDFV、DeviceCheck 不在容器里，清不掉，权限弹窗可能不会重新出现——与安卓清除存储不完全一致。")
        } else if !includeDocuments {
            result.append("Documents 未包含在内（开关默认关），本地文档和下载会保留。")
        }
        return result
    }
}

struct PrivacyResetResult {
    var deletedCount: Int
    var deletedBytes: Int64
    var skippedCount: Int
    var failedCount: Int
    var backupPath: String
}

struct PrivacyReset {
    let provider: SandboxAccessProvider
    /// 单文件大小上限：超过的跳过并如实报告，不静默删也不假装清了。
    /// 隐私重置可能碰到大缓存，给到 256 MiB；再大的多半是离线包/
    /// 媒体文件，备份一份的代价太高。
    var maxFileSize: Int64 = 256 * 1024 * 1024
    /// 备份后至少留出的空闲空间，避免把手机塞满。
    var freeSpaceMargin: Int64 = 100 * 1024 * 1024

    /// 默认清理范围（容器内相对路径）。
    static let baseRoots: [String] = [
        "Library/Caches",
        "Library/Preferences",
        "Library/Application Support",
        "Library/WebKit",
        "Library/HTTPStorages",
        "tmp",
    ]
    /// 永不删除的容器元数据文件名（任意目录层级同名都跳过）。
    static let metadataFileNames: Set<String> = [
        ".com.apple.mobile_container_manager.metadata.plist",
        "com.apple.mobile_container_manager.metadata.plist",
    ]

    private let fileManager = FileManager.default

    init(provider: SandboxAccessProvider) {
        self.provider = provider
    }

    static func roots(includeDocuments: Bool) -> [String] {
        includeDocuments ? baseRoots + ["Documents"] : baseRoots
    }

    static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter.string(fromByteCount: bytes)
    }

    // MARK: 预览（只列不删）

    func preview(for app: TargetApp,
                 includeDocuments: Bool,
                 clearAll: Bool = false) throws -> PrivacyPreview {
        let container = try validatedContainer(for: app)
        let scan = scanFiles(in: container,
                             includeDocuments: includeDocuments,
                             clearAll: clearAll)
        return makePreview(from: scan,
                           includeDocuments: includeDocuments,
                           clearAll: clearAll)
    }

    // MARK: 强重置（先全部备份，再删除）

    /// 备份目录由调用方传入新目录，如本 App 容器内
    /// `Backups/privacy-<bundleID>-<时间戳>/`。
    /// 任一备份失败即抛错且一个都不删；删除阶段个别文件失败
    /// 会继续删其余文件并在结果里如实报失败数，备份可还原。
    @discardableResult
    func reset(for app: TargetApp,
               includeDocuments: Bool,
               backupDirectory: URL,
               clearAll: Bool = false) throws -> PrivacyResetResult {
        let container = try validatedContainer(for: app)
        let scan = scanFiles(in: container,
                             includeDocuments: includeDocuments,
                             clearAll: clearAll)
        let candidates = scan.files
        let totalBytes = candidates.reduce(Int64(0)) { $0 + $1.fileSize }

        let manifestURL = backupDirectory.appendingPathComponent("manifest.json")
        if fileManager.fileExists(atPath: manifestURL.path) {
            throw PrivacyResetError.backupAlreadyExists(path: manifestURL.path)
        }

        // 备份前先查空间：不够就如实报错，一个都不删。
        if totalBytes > 0 {
            let free = freeBytes(at: backupDirectory)
            if totalBytes + freeSpaceMargin > free {
                throw PrivacyResetError.insufficientSpace(
                    neededBytes: totalBytes + freeSpaceMargin,
                    freeBytes: free)
            }
        }

        let filesRoot = backupDirectory
            .appendingPathComponent("files", isDirectory: true)
        do {
            try fileManager.createDirectory(
                at: filesRoot, withIntermediateDirectories: true)
        } catch {
            throw PrivacyResetError.backupFailed(
                path: filesRoot.path, reason: error.localizedDescription)
        }

        // 1) 先全部备份；任一失败清掉半成品备份目录，一个都不删。
        var entries: [BackupManifest.Entry] = []
        do {
            for candidate in candidates {
                let backupURL = filesRoot
                    .appendingPathComponent(candidate.relativePath)
                try fileManager.createDirectory(
                    at: backupURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try fileManager.copyItem(at: candidate.url, to: backupURL)
                entries.append(BackupManifest.Entry(
                    relativePath: candidate.relativePath,
                    originalPath: candidate.url.path,
                    backupPath: backupURL.path,
                    fileSize: candidate.fileSize))
            }
            // 2) manifest 在删除前落盘，中途崩溃也能按清单还原。
            let manifest = BackupManifest(
                bundleID: app.bundleID,
                createdAt: Date(),
                containerPath: container.path,
                entries: entries)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: manifestURL, options: [.atomic])
        } catch let error as PrivacyResetError {
            try? fileManager.removeItem(at: backupDirectory)
            throw error
        } catch {
            try? fileManager.removeItem(at: backupDirectory)
            throw PrivacyResetError.backupFailed(
                path: backupDirectory.path,
                reason: error.localizedDescription)
        }

        // 3) 最后才删除原件：逐个再校验在容器内、非元数据，
        // 先解除只读/不可变锁定。个别失败不中断，如实计数。
        var deletedCount = 0
        var deletedBytes: Int64 = 0
        var failedCount = 0
        for candidate in candidates {
            guard isInside(candidate.url, container: container),
                  !Self.metadataFileNames.contains(
                      candidate.url.lastPathComponent) else {
                failedCount += 1
                continue
            }
            CacheCleaner.unlockFile(atPath: candidate.url.path)
            do {
                try fileManager.removeItem(at: candidate.url)
                deletedCount += 1
                deletedBytes += candidate.fileSize
            } catch {
                failedCount += 1
            }
        }

        return PrivacyResetResult(
            deletedCount: deletedCount,
            deletedBytes: deletedBytes,
            skippedCount: scan.skippedCount,
            failedCount: failedCount,
            backupPath: backupDirectory.path)
    }

    // MARK: 还原（按 manifest 放回当前容器）

    /// 把隐私备份还原到目标 App 当前容器（按相对路径映射，
    /// App 重装导致容器 UUID 变化也能还原到新容器）。
    /// 返回还原文件数；备份副本缺失时抛错指出卡在哪个文件。
    @discardableResult
    func restore(manifest: BackupManifest, for app: TargetApp) throws -> Int {
        let container = try validatedContainer(for: app)
        var restored = 0
        for entry in manifest.entries {
            guard !Self.metadataFileNames.contains(
                (entry.relativePath as NSString).lastPathComponent) else {
                continue
            }
            let targetURL = container
                .appendingPathComponent(entry.relativePath)
                .standardizedFileURL
            guard isInside(targetURL, container: container) else {
                throw PrivacyResetError.pathOutsideContainer(
                    path: entry.relativePath)
            }
            let backupURL = URL(fileURLWithPath: entry.backupPath)
            guard fileManager.fileExists(atPath: backupURL.path) else {
                throw PrivacyResetError.backupMissing(path: entry.backupPath)
            }
            try fileManager.createDirectory(
                at: targetURL.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: targetURL.path) {
                CacheCleaner.unlockFile(atPath: targetURL.path)
                try fileManager.removeItem(at: targetURL)
            }
            try fileManager.copyItem(at: backupURL, to: targetURL)
            restored += 1
        }
        return restored
    }

    // MARK: - 内部：容器校验与文件枚举

    private struct ScannedFile {
        var url: URL
        var relativePath: String
        var root: String
        var fileSize: Int64
    }

    private struct ScanResult {
        var files: [ScannedFile] = []
        var skippedCount: Int = 0
        var skippedBytes: Int64 = 0
    }

    private func validatedContainer(for app: TargetApp) throws -> URL {
        let container = try provider.containerURL(forBundleID: app.bundleID)
            .standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
                  atPath: container.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw SandboxError.accessDenied(
                path: "容器扩展已消费但读不到目录：\(container.path)")
        }
        return container
    }

    /// 枚举清理范围内的普通文件。护栏：
    /// - 只收普通文件；符号链接跳过且不下降（防链接指向容器外）；
    /// - 标准化后校验在容器内，容器根本身不算；
    /// - 容器元数据文件永不收；
    /// - 超过单文件上限的跳过并计数，预览/结果如实报告。
    private func scanFiles(in container: URL,
                           includeDocuments: Bool,
                           clearAll: Bool = false) -> ScanResult {
        var result = ScanResult()
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey,
            .isSymbolicLinkKey, .fileSizeKey,
        ]
        // 隐私重置只扫指定子目录；清除全部数据扫整个容器，
        // 分组按顶层目录（Documents / Library / tmp / 根目录文件）。
        let scanRoots: [(label: String, url: URL)] = clearAll
            ? [(label: "容器全部", url: container)]
            : Self.roots(includeDocuments: includeDocuments).map {
                (label: $0,
                 url: container.appendingPathComponent($0, isDirectory: true))
            }
        for scanRoot in scanRoots {
            let rootURL = scanRoot.url
            // 根目录本身是符号链接时不跟随，整棵跳过。
            // （清除全部数据时根就是容器本身，已校验存在。）
            if !clearAll {
                let rootValues = try? rootURL.resourceValues(
                    forKeys: [.isSymbolicLinkKey])
                if rootValues?.isSymbolicLink == true {
                    result.skippedCount += 1
                    continue
                }
            }
            guard fileManager.fileExists(atPath: rootURL.path),
                  let enumerator = fileManager.enumerator(
                      at: rootURL,
                      includingPropertiesForKeys: keys,
                      options: [.skipsPackageDescendants])
            else { continue }

            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isSymbolicLink == true {
                    enumerator.skipDescendants()
                    result.skippedCount += 1
                    continue
                }
                guard values?.isRegularFile == true else { continue }
                let size = Int64(values?.fileSize ?? 0)
                let standardized = url.standardizedFileURL
                guard isInside(standardized, container: container) else {
                    result.skippedCount += 1
                    result.skippedBytes += size
                    continue
                }
                if Self.metadataFileNames.contains(
                    standardized.lastPathComponent) {
                    result.skippedCount += 1
                    result.skippedBytes += size
                    continue
                }
                guard size <= maxFileSize else {
                    result.skippedCount += 1
                    result.skippedBytes += size
                    continue
                }
                let relativePath = String(
                    standardized.path.dropFirst(container.path.count + 1))
                let groupLabel: String
                if clearAll {
                    let top = relativePath.split(separator: "/").first
                        .map(String.init) ?? relativePath
                    groupLabel = relativePath.contains("/")
                        ? top : "容器根目录文件"
                } else {
                    groupLabel = scanRoot.label
                }
                result.files.append(ScannedFile(
                    url: standardized,
                    relativePath: relativePath,
                    root: groupLabel,
                    fileSize: size))
            }
        }
        result.files.sort { $0.relativePath < $1.relativePath }
        return result
    }

    private func makePreview(from scan: ScanResult,
                             includeDocuments: Bool,
                             clearAll: Bool = false) -> PrivacyPreview {
        var groups: [PrivacyPreview.Group] = []
        // 清除全部数据按顶层目录分组（顺序固定，根目录文件最后）；
        // 隐私重置按清理子目录分组。
        let groupOrder = clearAll
            ? ["Documents", "Library", "tmp", "容器根目录文件"]
                + Array(Set(scan.files.map(\.root)))
                    .filter { !["Documents", "Library", "tmp",
                                "容器根目录文件"].contains($0) }
                    .sorted()
            : Self.roots(includeDocuments: includeDocuments)
        for root in groupOrder {
            let inRoot = scan.files.filter { $0.root == root }
            guard !inRoot.isEmpty else { continue }
            groups.append(PrivacyPreview.Group(
                root: root,
                fileCount: inRoot.count,
                totalBytes: inRoot.reduce(Int64(0)) { $0 + $1.fileSize }))
        }
        return PrivacyPreview(
            groups: groups,
            totalCount: scan.files.count,
            totalBytes: scan.files.reduce(Int64(0)) { $0 + $1.fileSize },
            skippedCount: scan.skippedCount,
            skippedBytes: scan.skippedBytes,
            includeDocuments: includeDocuments,
            clearAll: clearAll)
    }

    private func freeBytes(at url: URL) -> Int64 {
        // 备份目录可能还不存在，沿父目录向上找存在的路径查卷空间。
        var probe = url
        while !fileManager.fileExists(atPath: probe.path),
              probe.path != "/" {
            probe = probe.deletingLastPathComponent()
        }
        if let values = try? probe.resourceValues(
               forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        let attrs = try? fileManager.attributesOfFileSystem(
            forPath: probe.path)
        return (attrs?[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
    }

    /// 标准化路径前缀校验：必须严格位于容器之下（容器根不算内）。
    private func isInside(_ url: URL, container: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let prefix = container.standardizedFileURL.path + "/"
        return path.hasPrefix(prefix)
    }
}
