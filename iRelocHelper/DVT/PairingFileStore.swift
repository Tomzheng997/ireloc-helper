import Foundation
import os

/// 配对文件存放与获取。
///
/// 软件定位模拟要先有一份“配对文件”，证明本 App 是这台 iPhone
/// 信任过的机器。AltLoad 已经配过对的话，它容器里就有一份现成的
/// （Documents/Pairings/<设备>/rp_pairing_file.plist），
/// 本 App 用现有的沙盒逃逸层去它容器里读出来、复制一份到自己容器，
/// 用户不用再配一次。读不到时也可以手动导入文件。
///
/// 本 App 里统一存一份：Documents/Pairing/rp_pairing_file.plist，
/// 权限 0600（只有本 App 能读，里面有私钥，不要外传）。
///
/// 校验规则照 AltLoad PairingStore.checkPairingFile：
/// 必须是 plist，且含远程配对三件套 public_key / private_key / identifier。
/// Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
@MainActor
final class PairingFileStore: ObservableObject {
    static let shared = PairingFileStore()

    private static let logger = Logger(subsystem: "com.zailang.irelochelper", category: "Pairing")

    /// AltLoad 的 bundle ID（其 project.yml 里 PRODUCT_BUNDLE_IDENTIFIER）。
    /// 注意：免费签名重签时 bundle ID 后面可能被加上团队后缀，
    /// 精确找不到时会再按“包含 altload”在已装 App 里找。
    static let altLoadBundleID = "com.mirazbakis.altload"

    /// 配对文件名，与上游工具一致，导入导出都认这个名字。
    static let fileName = "rp_pairing_file.plist"

    /// 本 App 里配对文件的存放位置。
    static var fileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pairing", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// 现在有没有可用的配对文件。
    @Published private(set) var hasPairingFile: Bool = false
    /// 给用户看的状态大白话（成功/失败原因都在这里如实说）。
    @Published private(set) var statusMessage: String = ""
    /// 正在从 AltLoad 读取（可能要枚举容器，比较慢，界面转圈用）。
    @Published private(set) var isBusy: Bool = false

    init() {
        refresh()
    }

    /// 重新检查本地配对文件还在不在、合不合格，刷新状态文案。
    func refresh() {
        let url = Self.fileURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            hasPairingFile = false
            statusMessage = "还没有配对文件。点「从 AltLoad 读取」自动拿一份，或者点「导入配对文件」手动选一份。没有配对文件就做不了软件定位模拟。"
            return
        }
        do {
            try Self.validatePairingFile(at: url)
            hasPairingFile = true
            statusMessage = "配对文件已就绪，可以做软件定位模拟。"
        } catch {
            hasPairingFile = false
            statusMessage = "本地这份配对文件不合格：\(error.localizedDescription) 请重新从 AltLoad 读取，或导入一份新的。"
        }
    }

    // MARK: - 校验

    enum PairingError: LocalizedError {
        case emptyFile
        case notAPlist
        case missingKeys([String])
        case altLoadNotFound
        case altLoadNoPairingFile
        case readFailed(String)

        var errorDescription: String? {
            switch self {
            case .emptyFile:
                return "这个文件是空的。如果它在 iCloud 云盘里，先在「文件」App 里点开它让它下载下来，再重新导入。"
            case .notAPlist:
                return "这不是配对文件。请选择为这台 iPhone 生成的 rp_pairing_file.plist 文件。"
            case .missingKeys(let keys):
                return "这份配对文件缺了 \(keys.joined(separator: "、"))，用不了。请在 AltLoad 里重新配对，或导入一份完整的。"
            case .altLoadNotFound:
                return "没找到 AltLoad。可能它没装在这台手机上，或签名后的名字变了没认出来。可以改用「导入配对文件」手动选一份。"
            case .altLoadNoPairingFile:
                return "进到 AltLoad 里面了，但没找到配对文件。可能 AltLoad 还没配过对：先打开 AltLoad 完成一次配对，再回来点「从 AltLoad 读取」。"
            case .readFailed(let reason):
                return "读取失败：\(reason)"
            }
        }
    }

    /// 校验一份配对文件数据：非空、是 plist、含远程配对三件套。
    nonisolated static func validatePairingData(_ data: Data) throws {
        guard !data.isEmpty else { throw PairingError.emptyFile }
        guard let dict = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            throw PairingError.notAPlist
        }
        let required = ["public_key", "private_key", "identifier"]
        let missing = required.filter { dict[$0] == nil }
        guard missing.isEmpty else { throw PairingError.missingKeys(missing) }
    }

    static func validatePairingFile(at url: URL) throws {
        let data = (try? Data(contentsOf: url)) ?? Data()
        try validatePairingData(data)
    }

    // MARK: - 存入本 App

    /// 把校验通过的配对文件数据存到本 App 的固定位置，权限设 0600。
    private func store(_ data: Data) throws {
        try Self.validatePairingData(data)
        let destination = Self.fileURL
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: [.atomic])
        // 里面有私钥：只许本 App 自己读。
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: Int16(0o600))],
            ofItemAtPath: destination.path
        )
        hasPairingFile = true
    }

    // MARK: - 手动导入（配合 SwiftUI fileImporter）

    /// 导入用户用文件选择器选的配对文件。
    ///
    /// 用法（SwiftUI）：
    /// ```swift
    /// .fileImporter(isPresented: $showImporter,
    ///               allowedContentTypes: [.plist]) { result in
    ///     if case .success(let url) = result {
    ///         try? pairingStore.import(from: url)
    ///     }
    /// }
    /// ```
    /// 校验不合格会抛错且不覆盖已有的好文件；状态文案同步更新。
    func `import`(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            try store(data)
            statusMessage = "配对文件导入成功，可以做软件定位模拟。"
            Self.logger.info("配对文件已导入")
        } catch {
            statusMessage = "导入失败：\(error.localizedDescription)"
            throw error
        }
    }

    /// `import(from:)` 的别名，名字不带关键字，调用处更顺手。
    func importPairingFile(from url: URL) throws {
        try `import`(from: url)
    }

    /// 文件选择器本身失败等外部错误，写进状态文案给用户看。
    func noteExternalFailure(_ message: String) {
        statusMessage = message
    }

    /// 删除本 App 里存的配对文件（换文件/排查问题用）。
    func removePairingFile() {
        try? FileManager.default.removeItem(at: Self.fileURL)
        refresh()
    }

    // MARK: - 从 AltLoad 容器读取

    /// 用现有沙盒逃逸层进 AltLoad 的容器，把它的配对文件复制过来。
    ///
    /// AltLoad 把配对文件存在 Documents/Pairings/<设备文件夹>/
    /// rp_pairing_file.plist；这里在它 Documents 下递归找这个名字，
    /// 校验通过的取最新一份。找不到就如实报错，不假装成功。
    ///
    /// 注意：逃逸层同一时间只持一个容器扩展句柄，读取期间不要同时
    /// 跑缓存清理等同样进别人容器的功能。枚举容器可能要一两分钟，
    /// 本方法在后台线程执行，界面看 isBusy 转圈即可。
    func importFromAltLoad() async {
        guard !isBusy else { return }
        isBusy = true
        statusMessage = "正在去 AltLoad 里找配对文件，可能要等一会儿…"
        defer { isBusy = false }

        do {
            let data = try await Task.detached(priority: .userInitiated) {
                try Self.readPairingDataFromAltLoad()
            }.value
            try store(data)
            statusMessage = "已从 AltLoad 读到配对文件，可以做软件定位模拟。"
            Self.logger.info("已从 AltLoad 容器复制配对文件")
        } catch {
            statusMessage = "从 AltLoad 读取失败：\(error.localizedDescription)"
            Self.logger.error("从 AltLoad 读配对文件失败：\(error.localizedDescription, privacy: .public)")
            // 失败不覆盖已有的好文件；但状态文案要说清这次失败，
            // hasPairingFile 仍按本地实际文件算。
            hasPairingFile = FileManager.default.fileExists(atPath: Self.fileURL.path)
                && (try? Self.validatePairingFile(at: Self.fileURL)) != nil
        }
    }

    /// 后台线程执行：定位 AltLoad 容器 → 找配对文件 → 读出数据。
    /// 扩展句柄在读完（或失败）后释放，不长期占着。
    private nonisolated static func readPairingDataFromAltLoad() throws -> Data {
        let access = WorseQueryAccess()
        defer { access.releaseActive() }

        // 先按官方 bundle ID 精确找；重签后 ID 可能带团队后缀，
        // 找不到再枚举已装 App，按“包含 altload”找。
        let container: URL
        do {
            container = try access.containerURL(forBundleID: altLoadBundleID)
        } catch {
            logger.info("按 \(altLoadBundleID, privacy: .public) 没找到 AltLoad 容器（\(error.localizedDescription, privacy: .public)），枚举已装 App 再找")
            let apps = (try? access.listApps()) ?? []
            guard let match = apps.first(where: {
                $0.bundleID.lowercased().contains("altload")
            }) else {
                throw PairingError.altLoadNotFound
            }
            do {
                container = try access.containerURL(forBundleID: match.bundleID)
            } catch {
                throw PairingError.readFailed(
                    "找到了 AltLoad（\(match.bundleID)），但进不去它的容器：\(error.localizedDescription)。可以改用「导入配对文件」手动选一份。"
                )
            }
        }

        // containerURL 已消费扩展并保持持有，此刻读它容器里的文件。
        // AltLoad 存放在 Documents/Pairings/<设备>/rp_pairing_file.plist，
        // 也兜底找 Documents 根目录下的同名文件。
        let documents = container.appendingPathComponent("Documents", isDirectory: true)
        var candidates: [(url: URL, modified: Date)] = []
        let names: Set<String> = [fileName, "ALTPairingFile.plist", "pairingFile.plist"]
        if let enumerator = FileManager.default.enumerator(
            at: documents,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                // 只在 Documents 下浅层找，别把整个容器翻个底朝天。
                if url.pathComponents.count - documents.pathComponents.count > 4 {
                    enumerator.skipDescendants()
                    continue
                }
                guard names.contains(url.lastPathComponent) else { continue }
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                candidates.append((url, values?.contentModificationDate ?? .distantPast))
            }
        }

        guard !candidates.isEmpty else {
            throw PairingError.altLoadNoPairingFile
        }

        // 最新的优先；逐份校验，第一份合格的就用。
        var lastError: Error = PairingError.altLoadNoPairingFile
        for candidate in candidates.sorted(by: { $0.modified > $1.modified }) {
            do {
                let data = try Data(contentsOf: candidate.url)
                try validatePairingData(data)
                return data
            } catch {
                lastError = error
            }
        }
        throw PairingError.readFailed(
            "在 AltLoad 里找到 \(candidates.count) 份疑似配对文件，但都不合格：\(lastError.localizedDescription)"
        )
    }
}
