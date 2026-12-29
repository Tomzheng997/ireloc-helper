import Foundation

// MARK: - 沙盒访问层（worse_query 已接入，hotd0g 兜底占位）
//
// 背景（核实见 ~/workspace/ireloc-helper/research-exploit.md，2026-12-29）：
// - 目标设备 iPhone 16 Pro / iOS 27.3 beta 1。双路线：worse_query 优先
//   （27.3 beta 1 默认路线，27.3 beta 2 已修复），hotd0g 兜底
//   （worse_query 被封的版本仍可用）。
// - 本文件只定义接口与占位实现，不粘贴任何漏洞利用原语代码。
//   CacheCleaner 只依赖 SandboxAccessProvider 协议，逃逸层接入时
//   替换占位实现即可，上层清理/备份/还原逻辑不用改。
// - 许可：worse_query、hotd0g、WQ Files、Facet 均为 GPL 系
//   （GPL-3.0-or-later）。接入其代码后，本 App 以 GPL-3.0-or-later
//   管理源码；与 AGPL-3.0 的 iReloc 是两个独立 App、经快捷指令/URL
//   联动，不合并代码，无许可冲突。
// - Entitlements：只声明 1 个 App Group
//   （group.com.zailang.irelochelper，worse_query 必需；AltStore 免费
//   签名会在 IPA 已声明时自动创建，组 ID 可能被追加 team ID 后缀并
//   写入 Info.plist 的 ALTAppGroups）。
//   不要声明 Siri entitlement（com.apple.developer.siri）：hotd0g 不需要
//   它，网上“需要”的说法已被 WQ Files / Facet 实测证伪；声明了反而
//   要求免费 profile 给不了的授权，会导致签名被剥/失败。
// - 免费签名硬约束：provisioning profile 7 天过期，每设备最多 3 个
//   自签 App。AltStore + iReloc + 本辅助 App 正好占满 3 个名额；
//   开发调试期如需装 WQ Files 对照，先 deactivate 一个非必需 App。

/// 沙盒访问错误
enum SandboxError: Error, LocalizedError, Equatable {
    /// 该路线的逃逸原语尚未接入（占位实现统一抛此错）
    case notImplemented(route: String)
    /// 找不到目标 App 的数据容器（bundle ID 未装/枚举未命中）
    case containerNotFound(bundleID: String)
    /// 拿到路径但无权访问（token 失效、root 拥有的文件、系统拒绝等）
    case accessDenied(path: String)

    var errorDescription: String? {
        switch self {
        case .notImplemented(let route):
            return "沙盒访问路线 \(route) 尚未接入（接口占位）"
        case .containerNotFound(let bundleID):
            return "找不到 \(bundleID) 的数据容器"
        case .accessDenied(let path):
            return "无权访问：\(path)"
        }
    }
}

/// 沙盒访问提供者：负责“够到别的 App 容器”这一件事。
///
/// 实现约定（接入逃逸原语时遵守）：
/// - `containerURL(forBundleID:)` 返回目标 App 数据容器根目录的 URL，
///   且返回前应已消费沙盒扩展 token、确认该目录可列可读；
///   找不到抛 `containerNotFound`，够到但被拒抛 `accessDenied`。
/// - `listApps()` 返回已装 App 列表（bundle ID + 显示名 + 容器 UUID），
///   供 UI 选择清理目标。枚举方法见 research-exploit.md §4：
///   LaunchServices csstore 为主、容器 metadata plist 确认、
///   fsgetpath inode 扫描兜底。
/// - 实现内部须处理各自的残留清理（如 worse_query 中断后残留的
///   App Group 符号链接需下次启动自愈），不把半成品状态暴露给上层。
protocol SandboxAccessProvider {
    /// 路线名，用于 UI 展示与错误信息，如 "worse_query" / "hotd0g"
    var routeName: String { get }
    /// 当前环境下该路线是否可用（前置条件是否满足且原语已接入）。
    /// 占位实现一律返回 false，避免 UI 误以为可以真清理。
    func isAvailable() -> Bool
    /// 取目标 App 数据容器根目录
    func containerURL(forBundleID bundleID: String) throws -> URL
    /// 枚举已装 App
    func listApps() throws -> [TargetApp]
}

// MARK: - worse_query 路线（已接入）

/// worse_query 路线（优先）：官方仓库 forcequitOS/worse_query 的
/// worse_query.m/.h + pathleak.m/.h 已原样内嵌在 Cache/Escape/
/// （GPL-3.0-or-later，许可全文见工程根 LICENSE-worse_query-GPL-3.0.txt，
/// 2026-12-29 经用户确认复制接入，文件哈希与上游一致）。
/// 仓库 README 标注支持 iOS 26.0–26.7.2 / 27.2；此前研究认为
/// 27.3 beta 1 可用、beta 2 已修复——以真机实测为准，不预先保证。
/// 必须有 App Group（entitlements 已声明，AltStore 免费签名自动创建）。
///
/// 枚举：Data/Application 父目录不可列（请求 token 被拒 -6），
/// 用 pathleak 做 fsgetpath inode 扫描拿子容器路径（慢，首次可达
/// 数分钟），逐个消费扩展后读 xattr
/// com.apple.containermanager.identifier 得 bundle ID。
/// 映射结果缓存到 UserDefaults，containerURL 优先走缓存直达。
final class WorseQueryAccess: SandboxAccessProvider {
    let routeName = "worse_query"

    static let declaredAppGroup = "group.com.zailang.irelochelper"
    private static let cacheKey = "worseQuery.containerMap.v1"
    private static let containersRoot = "/private/var/mobile/Containers/Data/Application"

    /// 诊断日志回调（应用页日志），枚举每一步都记下来
    var onLog: ((String) -> Void)?

    /// 当前已消费、未释放的扩展句柄（同一时间只持一个）
    private var activeHandle: Int64 = -255
    private var activePath: String?

    init() {
        // hotd0g 原语的诊断日志接进应用页，真机排查时能看到每一步返回。
        hd_set_logger { [weak self] line in
            self?.onLog?("hotd0g: \(line)")
        }
    }

    /// 候选 App Group ID：签名工具可能给组 ID 加团队后缀并写进
    /// Info.plist 的 ALTAppGroups，也可能只写进描述文件权益里，
    /// 两个来源都查，再加工程声明的原始 ID 兜底。
    var appGroupCandidates: [String] {
        var candidates: [String] = []
        if let groups = Bundle.main.object(
            forInfoDictionaryKey: "ALTAppGroups") as? [String] {
            candidates += groups
        }
        candidates += Self.profileEntitlementGroups()
        candidates.append(Self.declaredAppGroup)
        var seen = Set<String>()
        return candidates.filter { seen.insert($0).inserted }
    }

    /// 真正能拿到容器的那个组 ID；都拿不到时返回第一个候选，
    /// 错误信息里能看出实际用的 ID。
    var effectiveAppGroup: String {
        for candidate in appGroupCandidates
        where FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: candidate) != nil {
            return candidate
        }
        return appGroupCandidates.first ?? Self.declaredAppGroup
    }

    var hasAppGroupContainer: Bool {
        appGroupCandidates.contains {
            FileManager.default.containerURL(
                forSecurityApplicationGroupIdentifier: $0) != nil
        }
    }

    /// 从内嵌描述文件里读实际授予的 App Group 权益。
    /// 描述文件是签名过的，中间嵌着一份 XML plist，截出来解析。
    static func profileEntitlementGroups() -> [String] {
        guard let path = Bundle.main.path(
                forResource: "embedded", ofType: "mobileprovision"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>"),
              let plistData = String(text[start.lowerBound..<end.upperBound])
                .data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(
                from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements[
                "com.apple.security.application-groups"] as? [String]
        else { return [] }
        return groups
    }

    func isAvailable() -> Bool {
        // 前置条件判断：App Group 容器存在。真正的逃逸成败只能在
        // 消费扩展时知道（失败抛 accessDenied 并带错误码），不在此预探。
        hasAppGroupContainer
    }

    // MARK: 扩展消费/释放

    /// 消费指向 path 的沙盒扩展。成功返回句柄并保持持有，
    /// 直到 releaseActive() 或下一次消费。错误码含义见上游 PoC：
    /// -1 访问 App Group 失败 / -2 函数解析失败 / -3 创建 query 失败 /
    /// -4 创建符号链接失败 / -5 query 被拒 / -6 内核拒绝发扩展 /
    /// -255 目标不存在。
    @discardableResult
    func consumeExtension(path: String) throws -> Int64 {
        if activeHandle > 0, activePath == path { return activeHandle }
        releaseActive()
        // iOS 26 上 AppGroup 父目录需要 alt_flags；27 起不用（上游 PoC 逻辑）
        let altFlags = path.contains("Containers/Shared/AppGroup")
            && ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 26
        // create_dir=true 只跳过 lstat 存在性检查：沙盒里 lstat 别的应用
        // 容器会被拒（-255），GestaltX 也恒传 true。路径来自 LS 数据库，
        // 不存在时后续操作会如实报错。
        // 27.x 上 worse_query 的令牌对 Data/Application 会被内核拒绝
        // （-6，实测 27.3 beta 1），所以拿到句柄后必须实测目录能列，
        // 列不出就改走 hotd0g 路线（PhotosFileProvider 路径穿越）。
        let handle = worse_query(path, effectiveAppGroup, altFlags, true)
        if handle > 0, isReadableDirectory(path) {
            activeHandle = handle
            activePath = path
            return handle
        }
        if handle > 0 { worse_query_release(handle) }
        onLog?("进容器：worse_query 令牌打不开 \((path as NSString).lastPathComponent)（返回 \(handle)），改走 hotd0g")
        let grant = hd_photos_grant(path) as NSDictionary
        let hotHandle = (grant["handle"] as? NSNumber)?.int64Value ?? -1
        let grantOK = (grant["ok"] as? Bool) ?? false
        if (hotHandle > 0 || grantOK), isReadableDirectory(path) {
            onLog?("进容器：hotd0g 已打开 \((path as NSString).lastPathComponent)（handle \(hotHandle)）")
            activeHandle = hotHandle > 0 ? hotHandle : 0
            activePath = path
            return activeHandle
        }
        if hotHandle > 0 { worse_query_release(hotHandle) }
        let detail = (grant["error"] as? String) ?? "handle=\(hotHandle) ok=\(grantOK)"
        throw SandboxError.accessDenied(
            path: "\(path)（worse_query \(handle)，hotd0g \(detail)）")
    }

    /// 真正能列出目录内容才算拿到了访问权：fileExists 在扩展无效时也可能
    /// 返回真，只有 contentsOfDirectory 成功才说明沙盒放行。
    private func isReadableDirectory(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return false }
        return (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil
    }

    func releaseActive() {
        if activeHandle > 0 {
            worse_query_release(activeHandle)
        }
        activeHandle = -255
        activePath = nil
    }

    // MARK: 容器定位

    func containerURL(forBundleID bundleID: String) throws -> URL {
        // 0) 权威路径：containermanager 按 bundle ID 精确查，不依赖 csstore
        //    记录配对。csstore 解析是启发式的，实测同一 App 三次解析出过
        //    三个不同 UUID，清错容器比清不掉更危险，所以优先走这里。
        var querySummary: NSString?
        if let queried = containerPathForBundleID(bundleID, &querySummary) {
            onLog?("容器定位：\(querySummary ?? "identifiers 查询命中")")
            do {
                let url = try verifiedContainer(queried, bundleID: bundleID)
                var map = cachedContainerMap()
                map[bundleID] = queried
                saveContainerMap(map)
                return url
            } catch {
                onLog?("容器定位：identifiers 查到的路径进不去（\(error.localizedDescription)）")
            }
        } else if let querySummary {
            onLog?("容器定位：\(querySummary)")
        }
        // 1) 缓存映射直达，避免每次全量 inode 扫描
        if let cachedRaw = cachedContainerMap()[bundleID] {
            let cached = cachedRaw.hasPrefix("/var/")
                ? "/private" + cachedRaw : cachedRaw
            do {
                return try verifiedContainer(cached, bundleID: bundleID)
            } catch {
                // 缓存失效（App 重装换 UUID）或映射错配：清掉该条，落到全量枚举
                var map = cachedContainerMap()
                map.removeValue(forKey: bundleID)
                saveContainerMap(map)
            }
        }
        let apps = try listApps()
        guard let app = apps.first(where: { $0.bundleID == bundleID }),
              let uuid = app.containerUUID else {
            let map = cachedContainerMap()
            let similar = map.keys.filter {
                let lower = $0.lowercased()
                return lower.contains("meituan") || lower.contains("sankuai")
            }.sorted()
            onLog?("容器定位：映射表 \(map.count) 条里没有 \(bundleID)；相近条目：\(similar.isEmpty ? "无" : similar.joined(separator: ", "))")
            throw SandboxError.containerNotFound(bundleID: bundleID)
        }
        let path = "\(Self.containersRoot)/\(uuid)"
        return try verifiedContainer(path, bundleID: bundleID)
    }

    /// 消费扩展并核对容器归属（xattr 里的 bundle ID），避免 csstore
    /// 配对错位时清到别的 App。归属读不到时不拦，读到且不一致就拒绝。
    private func verifiedContainer(_ path: String, bundleID: String) throws -> URL {
        try consumeExtension(path: path)
        if let actual = containerIdentifier(atPath: path), !actual.isEmpty,
           actual != bundleID {
            releaseActive()
            onLog?("容器定位：映射错配，\((path as NSString).lastPathComponent) 实际属于 \(actual)，不是 \(bundleID)")
            throw SandboxError.accessDenied(
                path: "\(path) 实际属于 \(actual)，不是 \(bundleID)，拒绝操作")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    /// 全量枚举已装 App。pathleak inode 扫描很慢（上游注释：
    /// reliable but insanely slow），调用方应在后台线程执行并给用户进度提示；
    /// 结果写缓存，后续 containerURL 不再全扫。
    func listApps() throws -> [TargetApp] {
        guard hasAppGroupContainer else {
            throw SandboxError.accessDenied(path: "App Group \(effectiveAppGroup) 容器不存在")
        }
        let started = Date()
        // 快路一：LaunchServices 直接给 bundle ID -> 容器路径。
        // 部分 iOS 版本上 fsgetpath 只能解析自己文件，inode 慢扫
        // 扫多久都是 0（2026-12-30 真机实证），所以先走这条。
        var lsSummary: NSString?
        if let lsMap = containerListFromLaunchServices(&lsSummary),
           lsMap.count > 1 {
            if let lsSummary { onLog?("枚举容器：\(lsSummary)") }
            var apps: [TargetApp] = []
            var map: [String: String] = [:]
            for (path, bundleID) in lsMap {
                apps.append(TargetApp(
                    bundleID: bundleID, displayName: bundleID,
                    containerUUID: (path as NSString).lastPathComponent))
                map[bundleID] = path
            }
            saveContainerMap(map)
            onLog?("枚举容器：LaunchServices 识别到 \(apps.count) 个应用，不用慢扫")
            return apps.sorted { $0.bundleID < $1.bundleID }
        }
        if let lsSummary { onLog?("枚举容器：\(lsSummary)，改读 LS 数据库") }
        // 快路二：LaunchServices 数据库文件（lsd 的 csstore）。
        var storeSummary: NSString?
        if let storeMap = containerListFromLSStore(effectiveAppGroup, &storeSummary),
           storeMap.count > 1 {
            if let storeSummary { onLog?("枚举容器：\(storeSummary)") }
            var apps: [TargetApp] = []
            var map: [String: String] = [:]
            for (path, bundleID) in storeMap {
                apps.append(TargetApp(
                    bundleID: bundleID, displayName: bundleID,
                    containerUUID: (path as NSString).lastPathComponent))
                map[bundleID] = path
            }
            saveContainerMap(map)
            onLog?("枚举容器：LS 数据库识别到 \(apps.count) 个应用，不用慢扫")
            return apps.sorted { $0.bundleID < $1.bundleID }
        }
        if let storeSummary { onLog?("枚举容器：\(storeSummary)，改试容器管理器") }
        // 快路二：容器管理器查询列路径，再逐个读 identifier。
        var mcmSummary: NSString?
        var children = containerListFromContainerManager(&mcmSummary) ?? []
        if let mcmSummary { onLog?("枚举容器：\(mcmSummary)") }
        // 兜底：父目录扩展直列，再不行 inode 慢扫。
        if children.isEmpty {
            children = parentDirectoryChildren()
        }
        if children.isEmpty {
            let baseline = try baselineInode()
            onLog?("枚举容器：父目录直列没拿到，改用 inode 扫描（上限 \(baseline)），可能要一两分钟")
            children = pathleak(Self.containersRoot, baseline) ?? []
        }
        onLog?("枚举容器：扫到 \(children.count) 个容器目录，耗时 \(Int(Date().timeIntervalSince(started))) 秒")
        var apps: [TargetApp] = []
        var map: [String: String] = [:]
        var consumeOK = 0
        var identifierOK = 0
        var firstError: String?
        for path in children {
            // 逐个消费扩展读 bundle ID，读完即释放，保持单句柄
            do {
                try consumeExtension(path: path)
            } catch {
                if firstError == nil { firstError = error.localizedDescription }
                continue
            }
            consumeOK += 1
            let bundleID = containerIdentifier(atPath: path)
            releaseActive()
            guard let bundleID, !bundleID.isEmpty else { continue }
            identifierOK += 1
            let uuid = (path as NSString).lastPathComponent
            apps.append(TargetApp(bundleID: bundleID,
                                  displayName: bundleID,
                                  containerUUID: uuid))
            map[bundleID] = path
        }
        onLog?("枚举容器：扩展消费成功 \(consumeOK)/\(children.count)，读到 bundle ID \(identifierOK) 个")
        if let firstError {
            onLog?("枚举容器：第一个失败原因：\(firstError)")
        }
        if !apps.isEmpty {
            let sample = apps.prefix(8).map(\.bundleID).joined(separator: ", ")
            onLog?("枚举容器：识别到的应用示例：\(sample)")
        }
        if !map.isEmpty { saveContainerMap(map) }
        return apps.sorted { $0.bundleID < $1.bundleID }
    }

    /// 父目录扩展直列容器目录；拿不到扩展或列不出返回空。
    private func parentDirectoryChildren() -> [String] {
        do {
            try consumeExtension(path: Self.containersRoot)
        } catch {
            onLog?("枚举容器：父目录扩展没拿到（\(error.localizedDescription)）")
            return []
        }
        defer { releaseActive() }
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: Self.containersRoot, isDirectory: true),
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles])) ?? []
        let dirs = urls.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.map(\.path)
        if !dirs.isEmpty {
            onLog?("枚举容器：父目录直列拿到 \(dirs.count) 个容器目录")
        }
        return dirs
    }

    /// 自检探针：分别测 AppGroup 父目录与数据容器父目录。
    /// AppGroup 能列只说明 worse_query 本身没坏，不代表能跨到别的应用；
    /// 只有 Data/Application 能列，清理别的应用缓存才有前提。
    func probeEscape() -> String {
        let appGroupParent = "/private/var/mobile/Containers/Shared/AppGroup"
        let dataParent = "/private/var/mobile/Containers/Data/Application"
        var lines: [String] = []
        var dataOK = false
        for (label, path) in [("AppGroup 父目录", appGroupParent),
                              ("数据容器父目录", dataParent)] {
            do {
                try consumeExtension(path: path)
                let count = (try? FileManager.default.contentsOfDirectory(atPath: path))?.count ?? -1
                releaseActive()
                if count >= 0 {
                    lines.append("✅ \(label)可列（\(count) 项）")
                    if path == dataParent { dataOK = true }
                } else {
                    lines.append("⚠️ \(label)：扩展已拿到但列不出目录")
                }
            } catch {
                lines.append("❌ \(label)：\(error.localizedDescription)")
            }
        }
        lines.append(dataOK
            ? "结论：数据容器父目录可列，清理路线可用"
            : "结论：只能到 AppGroup，进不了 Data/Application——清别的应用缓存这一步当前不可用")
        return lines.joined(separator: "\n")
    }

    // MARK: 辅助

    /// 在自己临时目录建文件取 inode 作 pathleak 扫描上限（上游 PoC 法）
    private func baselineInode() throws -> UInt64 {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(".baseline_\(UUID().uuidString)")
        try "helloworld".write(to: url, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: url) }
        var info = stat()
        guard stat(url.path, &info) == 0 else {
            throw SandboxError.accessDenied(path: "无法取得 baseline inode")
        }
        return info.st_ino
    }

    /// 读容器 xattr 里的 bundle ID（须先消费该容器的扩展）
    private func containerIdentifier(atPath path: String) -> String? {
        var buf = [CChar](repeating: 0, count: 512)
        let len = getxattr(path, "com.apple.containermanager.identifier",
                           &buf, buf.count - 1, 0, 0)
        guard len > 0 else { return nil }
        return String(cString: buf)
    }

    private func cachedContainerMap() -> [String: String] {
        UserDefaults.standard.dictionary(forKey: Self.cacheKey) as? [String: String] ?? [:]
    }

    private func saveContainerMap(_ map: [String: String]) {
        UserDefaults.standard.set(map, forKey: Self.cacheKey)
    }
}

// MARK: - hotd0g 占位实现

/// hotd0g 路线（兜底）：作者称覆盖 iOS 15.0–27.3 RC，worse_query
/// 被封的 27.3 beta 2+ 仍可用；无需特殊 entitlement，免费 Apple ID
/// 签名实测可跑（不要声明 Siri entitlement，见文件头注释）。
///
/// 下一步接入点：
/// 1. hotd0g 不是 Swift 包，是 PoC 工程；把原语源码（VoiceShortcuts
///    XPC 连接、伪造 FileProvider bookmark、PhotosFileProvider 路径
///    穿越、LocalStorage fid 路线）以 GXHotd0gAccess.h/.m 式薄层
///    内嵌进工程（GPL-3.0-or-later）。iOS 18+ 需要 FileProvider
///    carrier，借鉴 Facet / WQ Files 的 placeholder carrier 自造法，
///    不依赖用户选文件夹或开 iCloud Drive。
/// 2. `containerURL` / `listApps`：hotd0g 下 `Data/Application`
///    父目录是普通文件夹、拿到 grant 后可直接列，再用各容器
///    metadata plist 的 MCMMetadataIdentifier 映射 bundle ID。
/// 3. 已知坑：iOS 27.2+ 的 Library/Caches、Library/Preferences
///    拒绝自身 grant，要用 Library 的 grant 打开；siriactionsd 会
///    累积不释放的沙盒扩展，长时间全量扫描可能被拖卡（4097/EPERM），
///    需控制扫描量。4097 也可能是签名 bundle ID 不一致或
///    siriactionsd 卡死（重启可解），与 entitlement 无关。
struct Hotd0gAccess: SandboxAccessProvider {
    let routeName = "hotd0g"

    func isAvailable() -> Bool {
        // 占位：原语未接入。接入后按 carrier 能否自造 / XPC 是否
        // 连通判断；无 App Group 时自动降级到本路线。
        false
    }

    func containerURL(forBundleID bundleID: String) throws -> URL {
        throw SandboxError.notImplemented(route: routeName)
    }

    func listApps() throws -> [TargetApp] {
        throw SandboxError.notImplemented(route: routeName)
    }
}

// MARK: - 路线选择

/// 双路线选择：worse_query 优先、hotd0g 兜底（research-exploit.md 结论）。
/// 两条都不可用时返回 nil，UI 应明确显示“逃逸层不可用”，不要假装能清理。
enum SandboxAccessFactory {
    static var allProviders: [SandboxAccessProvider] {
        [WorseQueryAccess(), Hotd0gAccess()]
    }

    static func preferredProvider() -> SandboxAccessProvider? {
        allProviders.first { $0.isAvailable() }
    }
}
