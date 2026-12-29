import Foundation
import Darwin

// MARK: - 定位缓存清理（dryRun 默认、先备份后删、可还原）
//
// 用途：iReloc 虚拟定位联动前，清掉目标 App 缓存的真实定位/城市，
// 避免它拿旧缓存盖过模拟坐标（见 research-exploit.md 与联动设计）。
//
// 重要前提：
// - 目标 App 必须先被用户划掉关闭再清理。非越狱无法强杀别的 App；
//   目标 App 若还在运行，退出时可能把内存里的旧缓存写回，清理白做。
// - 本模块只删“疑似定位缓存文件”（按路径关键词匹配），不改文件内容、
//   不动账号/登录态类文件。匹配是启发式的，dryRun 列表应先给用户看。
// - 清理改不了定位来源标识（外设产生标记由 locationd 盖章），
//   也管不了 IP / Wi-Fi / 服务器账号历史等旁证；本模块只做缓存卫生。

/// 一次清理的备份清单，写入备份目录的 manifest.json，可据此还原。
struct BackupManifest: Codable, Equatable {
    struct Entry: Codable, Equatable {
        /// 相对目标 App 容器根目录的路径
        var relativePath: String
        /// 删除前的原始绝对路径
        var originalPath: String
        /// 备份副本的绝对路径
        var backupPath: String
        /// 文件大小（字节）
        var fileSize: Int64
    }

    /// 目标 App 的 bundle ID
    var bundleID: String
    /// 清理（备份）时间
    var createdAt: Date
    /// 目标 App 数据容器根目录（还原时校验原路径必须在此之下）
    var containerPath: String
    var entries: [Entry]
}

enum CacheCleanerError: Error, LocalizedError {
    /// 备份目录已有 manifest.json，拒绝覆盖既有备份
    case backupAlreadyExists(path: String)
    /// manifest 里的路径越出容器范围，拒绝还原（防篡改/误操作）
    case pathOutsideContainer(path: String)
    /// 备份副本不存在，无法还原
    case backupMissing(path: String)

    var errorDescription: String? {
        switch self {
        case .backupAlreadyExists(let path):
            return "备份目录已有清单，拒绝覆盖：\(path)"
        case .pathOutsideContainer(let path):
            return "路径不在目标容器内，拒绝操作：\(path)"
        case .backupMissing(let path):
            return "备份文件不存在，无法还原：\(path)"
        }
    }
}

/// 定位缓存清理器。只依赖 SandboxAccessProvider 拿容器路径，
/// 逃逸层未接入时 provider 会抛 notImplemented，本模块随之报错，
/// 不会误报“清理成功”。
struct CacheCleaner {
    let provider: SandboxAccessProvider
    /// 单文件大小上限（字节）：超过的疑似文件不列入、不删，
    /// 防止把地图离线包之类的大文件当缓存误删。默认 64 MiB。
    var maxFileSize: Int64 = 64 * 1024 * 1024
    /// 疑似定位缓存的路径关键词（小写匹配相对路径全串）。
    /// 注意 "map" 是子串匹配，可能命中无关文件——这正是 dryRun
    /// 先行、列表给用户确认的原因。
    var keywords: [String] = [
        "location", "map", "geo", "gps", "coord",
        "city", "place", "poi", "amap", "baidu",
        "lbs", "geocode", "nearby", "latitude", "longitude",
        "district", "region",
    ]
    /// 只在这些容器子目录里找，不全容器乱扫
    var searchRoots: [String] = [
        "Library/Caches",
        "Library/Preferences",
        "Library/Application Support",
        "Library/WebKit",
        "Library/HTTPStorages",
        "Documents",
        "tmp",
    ]
    /// 内容扫描：定位信息不只在缓存目录、也不只在文件名带 location
    /// 的文件里——数据库（SQLite/MMKV/Realm）、偏好 plist 的值、
    /// WebKit 本地存储里都可能存经纬度/城市。开启后，文件名没命中
    /// 但内容含定位关键词的文件也列入候选。风险比文件名匹配高
    /// （可能连带账号数据），所以默认关、预览时强制开给用户看，
    /// 清理时由每个应用的开关决定，照样先备份可还原。
    var contentScanEnabled: Bool = false
    var contentKeywords: [String] = [
        "latitude", "longitude", "gcj02", "wgs84", "cityname",
        "locationcity", "lbs_", "\"lat\"", "\"lng\"",
        "经度", "纬度", "定位城市",
    ]
    /// 内容扫描单文件上限，太大的不读（防卡、防误伤离线地图包）
    var maxContentScanSize: Int64 = 8 * 1024 * 1024

    private let fileManager = FileManager.default

    init(provider: SandboxAccessProvider) {
        self.provider = provider
    }

    // MARK: dryRun（默认路径：只列不删）

    /// 列出目标 App 容器内疑似定位缓存文件的相对路径（排序后返回）。
    /// 不删除任何东西。UI 默认先走这里，把列表给用户确认后再 clean。
    func dryRun(for app: TargetApp) throws -> [String] {
        let container = try validatedContainer(for: app)
        return try candidateFiles(in: container).map(\.relativePath).sorted()
    }

    /// 带命中原因的预览：文件名匹配 / 内容含某定位关键词。
    /// 预览时无论清理开关如何都做内容扫描，让用户看清全貌。
    struct CandidateInfo {
        var relativePath: String
        var reason: String
        var fileSize: Int64
    }

    func dryRunDetailed(for app: TargetApp) throws -> [CandidateInfo] {
        var scanner = self
        scanner.contentScanEnabled = true
        let container = try scanner.validatedContainer(for: app)
        return try scanner.candidateFiles(in: container)
            .sorted { $0.relativePath < $1.relativePath }
            .map { CandidateInfo(relativePath: $0.relativePath,
                                 reason: $0.reason,
                                 fileSize: $0.fileSize) }
    }

    // MARK: clean（先备份 + 写 manifest，再删除）

    /// 清理疑似定位缓存：先把待删文件逐个复制到 `backupDirectory`
    /// （保持相对路径，放在其 `files/` 子目录下），写 manifest.json，
    /// 全部备份成功后才开始删除。任一备份失败即抛错、一个都不删。
    ///
    /// - Parameter backupDirectory: 本次清理专属的备份目录（不存在会创建；
    ///   已有 manifest.json 则拒绝覆盖）。调用方应为每次清理传新目录，
    ///   如本 App 容器内 `Backups/<bundleID>-<时间戳>/`。
    /// - Returns: 备份清单；无待删文件时 entries 为空、仍写 manifest。
    @discardableResult
    func clean(for app: TargetApp, backupDirectory: URL) throws -> BackupManifest {
        let container = try validatedContainer(for: app)
        let candidates = try candidateFiles(in: container)

        let manifestURL = backupDirectory.appendingPathComponent("manifest.json")
        if fileManager.fileExists(atPath: manifestURL.path) {
            throw CacheCleanerError.backupAlreadyExists(path: manifestURL.path)
        }
        let filesRoot = backupDirectory.appendingPathComponent("files", isDirectory: true)
        try fileManager.createDirectory(at: filesRoot, withIntermediateDirectories: true)

        // 1) 先全部备份
        var entries: [BackupManifest.Entry] = []
        for candidate in candidates {
            let backupURL = filesRoot.appendingPathComponent(candidate.relativePath)
            try fileManager.createDirectory(
                at: backupURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: candidate.url, to: backupURL)
            entries.append(BackupManifest.Entry(
                relativePath: candidate.relativePath,
                originalPath: candidate.url.path,
                backupPath: backupURL.path,
                fileSize: candidate.fileSize
            ))
        }

        // 2) 写 manifest（删之前落盘，中途崩溃也能按清单还原）
        let manifest = BackupManifest(
            bundleID: app.bundleID,
            createdAt: Date(),
            containerPath: container.path,
            entries: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: manifestURL, options: [.atomic])

        // 3) 最后才删除原件（逐个再校验仍在容器内）。
        // 先解除可能存在的只读/不可变锁定，否则删不掉。
        for candidate in candidates {
            try ensureInside(candidate.url, container: container)
            Self.unlockFile(atPath: candidate.url.path)
            try fileManager.removeItem(at: candidate.url)
        }
        return manifest
    }

    // MARK: restore（按 manifest 还原）

    /// 按备份清单把文件复制回原位置。原位置已有文件时先移除再还原
    /// （以备份为准）。manifest 路径越出容器、或备份副本缺失时抛错；
    /// 已还原的前几个文件不回滚，错误信息会指出卡在哪个文件。
    func restore(manifest: BackupManifest) throws {
        let container = URL(fileURLWithPath: manifest.containerPath, isDirectory: true)
        for entry in manifest.entries {
            let originalURL = URL(fileURLWithPath: entry.originalPath)
            let backupURL = URL(fileURLWithPath: entry.backupPath)
            try ensureInside(originalURL, container: container)
            guard fileManager.fileExists(atPath: backupURL.path) else {
                throw CacheCleanerError.backupMissing(path: entry.backupPath)
            }
            try fileManager.createDirectory(
                at: originalURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if fileManager.fileExists(atPath: originalURL.path) {
                Self.unlockFile(atPath: originalURL.path)
                try fileManager.removeItem(at: originalURL)
            }
            try fileManager.copyItem(at: backupURL, to: originalURL)
        }
    }

    /// 从备份目录读回 manifest.json（还原入口的便捷封装）
    func loadManifest(from backupDirectory: URL) throws -> BackupManifest {
        let manifestURL = backupDirectory.appendingPathComponent("manifest.json")
        let data = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupManifest.self, from: data)
    }

    // MARK: snapshot（锁定当前定位缓存：只复制不删除）

    /// 把当前疑似定位缓存复制一份到 `snapshotDirectory`（含 manifest），
    /// 原件不动。用途：目标 App 重新获取定位并写好缓存、被用户划掉后，
    /// 把这份缓存锁定存档；以后每次「清理并启动」先清旧缓存、再把
    /// 这份锁定缓存放回去，目标 App 启动时看到的就是锁定位置的缓存。
    @discardableResult
    func snapshot(for app: TargetApp, snapshotDirectory: URL) throws -> BackupManifest {
        let container = try validatedContainer(for: app)
        let candidates = try candidateFiles(in: container)
        let manifestURL = snapshotDirectory.appendingPathComponent("manifest.json")
        if fileManager.fileExists(atPath: manifestURL.path) {
            throw CacheCleanerError.backupAlreadyExists(path: manifestURL.path)
        }
        let filesRoot = snapshotDirectory.appendingPathComponent("files", isDirectory: true)
        try fileManager.createDirectory(at: filesRoot, withIntermediateDirectories: true)
        var entries: [BackupManifest.Entry] = []
        for candidate in candidates {
            let copyURL = filesRoot.appendingPathComponent(candidate.relativePath)
            try fileManager.createDirectory(
                at: copyURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fileManager.copyItem(at: candidate.url, to: copyURL)
            entries.append(BackupManifest.Entry(
                relativePath: candidate.relativePath,
                originalPath: candidate.url.path,
                backupPath: copyURL.path,
                fileSize: candidate.fileSize
            ))
        }
        let manifest = BackupManifest(
            bundleID: app.bundleID,
            createdAt: Date(),
            containerPath: container.path,
            entries: entries
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(manifest).write(to: manifestURL, options: [.atomic])
        return manifest
    }

    // MARK: 只读锁定 / 解锁（禁止目标 App 改写定位缓存）

    /// 把相对路径对应的缓存文件设为只读 + 不可变（uchg）。
    /// 文件不存在时先建空占位文件再锁定，目标 App 之后想在原路径
    /// 写新缓存会被系统拒绝。注意：个别 App 写缓存失败可能报错或
    /// 反复重试，这是「禁止改写」开关默认关的原因；随时可解锁还原。
    /// 返回成功锁定的文件数。
    @discardableResult
    func lockFilesReadOnly(relativePaths: [String], for app: TargetApp) throws -> Int {
        let container = try validatedContainer(for: app)
        var locked = 0
        for relativePath in relativePaths {
            let url = container.appendingPathComponent(relativePath)
            guard isInside(url, container: container) else { continue }
            try? fileManager.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            if !fileManager.fileExists(atPath: url.path) {
                fileManager.createFile(atPath: url.path, contents: Data())
            }
            try? fileManager.setAttributes(
                [.posixPermissions: 0o444], ofItemAtPath: url.path
            )
            // UF_IMMUTABLE (uchg) = 0x2
            if chflags(url.path, 0x2) == 0 { locked += 1 }
        }
        return locked
    }

    /// 解除只读/不可变锁定。空占位文件顺手删掉（恢复到无缓存状态），
    /// 有内容的锁定缓存只解锁不删除。返回处理的文件数。
    @discardableResult
    func unlockFiles(relativePaths: [String], for app: TargetApp) throws -> Int {
        let container = try validatedContainer(for: app)
        var handled = 0
        for relativePath in relativePaths {
            let url = container.appendingPathComponent(relativePath)
            guard isInside(url, container: container),
                  fileManager.fileExists(atPath: url.path) else { continue }
            Self.unlockFile(atPath: url.path)
            let size = (try? fileManager.attributesOfItem(atPath: url.path)[.size]
                as? NSNumber)?.int64Value ?? -1
            if size == 0 {
                try? fileManager.removeItem(at: url)
            }
            handled += 1
        }
        return handled
    }

    /// 单文件解锁：清不可变标志 + 恢复可写权限，失败静默（尽力而为）。
    static func unlockFile(atPath path: String) {
        _ = chflags(path, 0)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o644], ofItemAtPath: path
        )
    }

    // MARK: - 内部：容器校验与候选枚举

    private struct Candidate {
        var url: URL
        var relativePath: String
        var fileSize: Int64
        var reason: String
    }

    /// 经 provider 拿容器并校验存在；不存在抛 containerNotFound。
    /// provider 未接入时这里直接抛 notImplemented，清理不会假成功。
    private func validatedContainer(for app: TargetApp) throws -> URL {
        let container = try provider.containerURL(forBundleID: app.bundleID)
            .standardizedFileURL
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: container.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw SandboxError.accessDenied(
                path: "容器扩展已消费但读不到目录：\(container.path)")
        }
        return container
    }

    /// 递归枚举 searchRoots，挑出疑似定位缓存文件。安全护栏：
    /// - 只收普通文件；符号链接一律跳过（不止指向容器外者——
    ///   备份/删除语义对链接都容易出错，宁可漏清不可误删）；
    /// - 标准化后校验路径前缀，必须在容器内；
    /// - 单文件超过 maxFileSize 跳过；
    /// - 相对路径（小写）须含 keywords 之一。
    private func candidateFiles(in container: URL) throws -> [Candidate] {
        var results: [Candidate] = []
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey,
        ]

        for root in searchRoots {
            let rootURL = container.appendingPathComponent(root, isDirectory: true)
            guard fileManager.fileExists(atPath: rootURL.path) else { continue }
            guard let enumerator = fileManager.enumerator(
                at: rootURL,
                includingPropertiesForKeys: keys,
                options: [.skipsPackageDescendants]
            ) else { continue }

            for case let url as URL in enumerator {
                let values = try? url.resourceValues(forKeys: Set(keys))
                if values?.isSymbolicLink == true {
                    // 不跟随、不处理符号链接（目录链接也不下降）
                    enumerator.skipDescendants()
                    continue
                }
                guard values?.isRegularFile == true else { continue }

                let standardized = url.standardizedFileURL
                guard isInside(standardized, container: container) else { continue }

                let size = Int64(values?.fileSize ?? 0)
                guard size <= maxFileSize else { continue }

                let relativePath = String(
                    standardized.path.dropFirst(container.path.count + 1)
                )
                let lowered = relativePath.lowercased()
                if let hit = keywords.first(where: { lowered.contains($0) }) {
                    results.append(Candidate(
                        url: standardized,
                        relativePath: relativePath,
                        fileSize: size,
                        reason: "文件名含 \(hit)"
                    ))
                    continue
                }
                guard contentScanEnabled, size <= maxContentScanSize,
                      let keyword = contentMatch(at: standardized)
                else { continue }
                results.append(Candidate(
                    url: standardized,
                    relativePath: relativePath,
                    fileSize: size,
                    reason: "内容含定位信息（\(keyword)）"
                ))
            }
        }
        return results
    }

    /// 读文件内容找定位关键词（ASCII 不分大小写，中文按 UTF-8）。
    /// 数据库/plist/JSON 里的键名多为明文，这样能抓到文件名
    /// 看不出、内容里存了经纬度/城市的文件。读不到就跳过。
    private func contentMatch(at url: URL) -> String? {
        guard let data = try? Data(contentsOf: url), !data.isEmpty
        else { return nil }
        let lowered = Data(data.map { byte in
            (byte >= 65 && byte <= 90) ? byte + 32 : byte
        })
        for keyword in contentKeywords {
            let needle = Data(keyword.lowercased().utf8)
            if lowered.range(of: needle) != nil {
                return keyword
            }
        }
        return nil
    }

    /// 标准化路径前缀校验：path 必须严格位于 container 之下
    /// （container 本身不算“内”，防止把容器根当文件删）。
    private func isInside(_ url: URL, container: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let prefix = container.standardizedFileURL.path + "/"
        return path.hasPrefix(prefix)
    }

    private func ensureInside(_ url: URL, container: URL) throws {
        guard isInside(url, container: container) else {
            throw CacheCleanerError.pathOutsideContainer(path: url.path)
        }
    }
}
