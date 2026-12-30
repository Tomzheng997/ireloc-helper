import Foundation
import os

/// 开发者磁盘镜像（Developer Disk Image，DDI）。
///
/// iOS 17+ 做 DVT 软件定位模拟前，手机要先挂载一份开发者镜像。
/// 镜像文件打包在 App 里（Resources/DDI），首次拷到 Application Support/
/// DeveloperDiskImage 里，之后每次模拟直接用本地这份，不再下载。
///
/// 照 AltLoad（mirazbakis/AltLoad）的 DeveloperDiskImage 改写：
/// 同一份文件在三个镜像源各放一份，某个源被网络挡住就换下一个。
/// Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
enum DeveloperDiskImage {
    private static let logger = Logger(subsystem: "com.zailang.irelochelper", category: "DDI")

    /// 三个镜像源，内容相同，依次尝试。
    private static let bases = [
        "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/Xcode_iOS_DDI_Cryptex/",
        "https://raw.githubusercontent.com/doronz88/DeveloperDiskImage/main/PersonalizedImages/Xcode_iOS_DDI_Cryptex/",
        "https://cdn.jsdelivr.net/gh/doronz88/DeveloperDiskImage@main/PersonalizedImages/Xcode_iOS_DDI_Cryptex/",
    ]

    /// Rust 侧（idevice 的 Cryptex1 加载器）要读的文件：先清单，再清单点名的文件。
    static let files = [
        "BuildManifest.plist",
        "Image.dmg",
        "Image.dmg.trustcache",
        "Image.dmg.cryptex_info",
        "Image.dmg.root_hash",
    ]

    /// 镜像存放目录：Application Support/DeveloperDiskImage。
    static var directory: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("DeveloperDiskImage", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 五个文件是不是都已经在本地了。
    static var isDownloaded: Bool {
        files.allSatisfy {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// 还缺哪几个文件（界面提示用）。
    static var missingFiles: [String] {
        files.filter {
            !FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
    }

    /// 把缺的文件补齐下载，返回镜像目录。已经齐了就直接返回，不联网。
    ///
    /// - Parameter progress: 主线程回调，参数是给用户看的大白话进度文案
    ///   和 0~1 的完成比例（按文件个数算，下载单个文件时比例不变）。
    /// - Throws: 三个镜像源都下不下来时抛 `DDIError`，文案可直接给用户看。
    @discardableResult
    static func ensureDownloaded(
        progress: @escaping @MainActor (String, Double?) -> Void = { _, _ in }
    ) async throws -> URL {
        let dir = directory
        // 镜像已打包进 App（Resources/DDI），先从包里拷，不联网。
        copyBundledFiles(to: dir)
        let missing = missingFiles
        guard !missing.isEmpty else { return dir }

        for (index, name) in missing.enumerated() {
            let fraction = Double(index) / Double(missing.count)
            await progress(
                "正在下载开发者镜像（第 \(index + 1) 个，共 \(missing.count) 个），第一次要用，稍等一下…",
                fraction
            )
            let temp: URL
            do {
                temp = try await download(name)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DDIError.downloadFailed(name: name, reason: error.localizedDescription)
            }
            let destination = dir.appendingPathComponent(name)
            try? FileManager.default.removeItem(at: destination)
            do {
                try FileManager.default.moveItem(at: temp, to: destination)
            } catch {
                throw DDIError.downloadFailed(name: name, reason: "下载完存不进手机：\(error.localizedDescription)")
            }
        }
        await progress("开发者镜像准备好了。", 1)
        return dir
    }

    /// 把 App 包内 Resources/DDI 里的镜像文件拷到存放目录（已有的不覆盖）。
    private static func copyBundledFiles(to dir: URL) {
        for name in files {
            let destination = dir.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: destination.path) else { continue }
            let ext = (name as NSString).pathExtension
            let base = (name as NSString).deletingPathExtension
            let bundled = Bundle.main.url(forResource: base, withExtension: ext, subdirectory: "DDI")
                ?? Bundle.main.url(forResource: base, withExtension: ext)
            if let bundled {
                try? FileManager.default.copyItem(at: bundled, to: destination)
            }
        }
    }

    /// 从三个镜像源依次尝试下载一个文件，成功返回临时文件地址。
    private static func download(_ name: String) async throws -> URL {
        var problem: Error = DDIError.http(name: name, code: 0)
        for base in bases {
            guard let url = URL(string: base + name) else { continue }
            do {
                let (temp, response) = try await URLSession.shared.download(from: url)
                if let http = response as? HTTPURLResponse,
                   !(200..<300).contains(http.statusCode) {
                    try? FileManager.default.removeItem(at: temp)
                    throw DDIError.http(name: name, code: http.statusCode)
                }
                // 下到的是空文件（多半是被网络拦了返回的空响应）不算成功。
                let size = (try? FileManager.default.attributesOfItem(atPath: temp.path)[.size] as? NSNumber)??.int64Value ?? 0
                guard size > 0 else {
                    try? FileManager.default.removeItem(at: temp)
                    throw DDIError.http(name: name, code: 0)
                }
                return temp
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                logger.error("\(name, privacy: .public) 从 \(url.host() ?? "?", privacy: .public) 下载失败：\(error.localizedDescription, privacy: .public)")
                problem = error
            }
        }
        throw problem
    }

    /// 删掉已下载的镜像（比如 iOS 大版本升级后需要新镜像时手动清）。
    static func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    enum DDIError: LocalizedError {
        case http(name: String, code: Int)
        case downloadFailed(name: String, reason: String)

        var errorDescription: String? {
            switch self {
            case .http(let name, let code):
                return code == 0
                    ? "开发者镜像文件 \(name) 没下下来（网络可能挡住了下载地址）。换个网络或开代理后再试。"
                    : "开发者镜像文件 \(name) 没下下来（服务器返回 \(code)）。换个网络后再试。"
            case .downloadFailed(let name, let reason):
                return "开发者镜像没准备好：\(name) 下载失败。\(reason) 请检查网络后重试，第一次模拟才需要下载，之后不用。"
            }
        }
    }
}
