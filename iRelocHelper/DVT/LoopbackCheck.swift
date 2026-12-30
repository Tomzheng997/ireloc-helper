import Darwin
import Foundation
import os

/// 回环隧道检查 + 远程配对端口发现。
///
/// 背景：App 没法直接连自己这台 iPhone 的系统服务（remotepairingd
/// 不认回环连接是“另一台机器”）。AltLoad 的办法是借 WireGuard App
/// 里名为 AltLoad 的隧道：手机把发往 10.7.0.1 的包送进隧道，
/// 本 App 的 Rust 侧在隧道另一头应答、把包原样送回，
/// 连接看起来就像从外部机器发来的一样，系统服务就肯应答了。
///
/// 本文件只做两件只读的事：
/// 1. 查隧道开没开（utun 接口上有没有 10.7.x.x 地址）；
/// 2. 用 Bonjour 找 remotepairingd 广播的端口，拼 endpoints 给 Rust 侧。
/// 隧道应答端的启停走 FFI（ireloc_dvt_loopback_start/stop），
/// 在 DVTLocationSimulator 里调。
///
/// 照 AltLoad（mirazbakis/AltLoad）的 LoopbackVPN.isActive 与
/// RemotePairingPort 改写。
/// Based on AltLoad by mirazbakis – https://github.com/mirazbakis/AltLoad
enum LoopbackCheck {
    private static let logger = Logger(subsystem: "com.zailang.irelochelper", category: "Loopback")

    /// 隧道里“手机自己”的地址（WireGuard AltLoad 隧道的对端）。
    static let targetIP = "10.7.0.1"

    /// remotepairingd 常用端口。端口不固定（重启后可能变），
    /// Bonjour 查不到时拿它兜底，Rust 侧会逐个试。
    static let usualPorts = [49152]

    private static let lastPortKey = "dvt.remotePairingPort"

    /// 上次 Bonjour 查到的端口，查不到时优先试它。
    static var lastKnownPort: Int? {
        get {
            (UserDefaults.standard.object(forKey: lastPortKey) as? Int)
                .flatMap { $0 > 0 ? $0 : nil }
        }
        set { UserDefaults.standard.set(newValue, forKey: lastPortKey) }
    }

    // MARK: - 隧道开没开

    /// WireGuard 的 AltLoad 隧道开着时，手机上会多一个 utun 接口，
    /// 上面挂着 10.7.x.x 地址（本机端通常是 10.7.0.10）。
    /// 查到这种接口就判定隧道开着。照 AltLoad LoopbackVPN.isActive。
    static var isTunnelActive: Bool {
        let prefix = targetIP.split(separator: ".").prefix(2).joined(separator: ".") + "."
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return false }
        defer { freeifaddrs(head) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("utun"),
                  let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET),
                  (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0,
               String(cString: host).hasPrefix(prefix) {
                return true
            }
        }
        return false
    }

    /// 给用户看的隧道状态大白话。
    static var statusText: String {
        isTunnelActive
            ? "隧道开着，可以做软件定位模拟。"
            : "隧道没开。请打开 WireGuard，把 AltLoad 隧道打开，再回来。注意 iPhone 同时只能开一个 VPN，开别的会把这个顶掉。"
    }

    // MARK: - 本机地址（筛 Bonjour 结果用）

    /// 这台 iPhone 自己的全部 IPv4 地址（含回环）。
    /// Bonjour 会广播同一 Wi-Fi 下所有设备的配对服务，
    /// 靠“广播里的地址是不是我自己的”筛出本机那一条。
    static var ownAddresses: Set<String> {
        var result: Set<String> = []
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return result }
        defer { freeifaddrs(head) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard let addr = entry.pointee.ifa_addr,
                  addr.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                result.insert(String(cString: host))
            }
        }
        return result
    }

    // MARK: - endpoints 发现

    /// 一个可尝试的连接目标：隧道地址 + 端口，
    /// identifier/authTag 来自 Bonjour 广播，Rust 侧靠它们
    /// 确认连的是本机、且配对文件对得上。
    struct Endpoint: Sendable, Equatable {
        let host: String
        let port: Int
        var identifier: String? = nil
        var authTag: String? = nil

        /// 拼进 FFI config_json 的 endpoints 数组。
        /// 键名同时给 snake_case 与 camelCase，Rust 侧认哪个都行，
        /// 多余键一般会被忽略（集成时与 Rust 侧对一次契约）。
        var jsonObject: [String: Any] {
            var object: [String: Any] = ["host": host, "port": port]
            if let identifier { object["identifier"] = identifier }
            if let authTag {
                object["auth_tag"] = authTag
                object["authTag"] = authTag
            }
            return object
        }
    }

    /// 查本机 remotepairingd 的端口，返回 endpoints（好的排前面）。
    ///
    /// 顺序：Bonjour 广播查到的 → 上次查到的 → 常用端口 49152。
    /// Bonjour 查不到也不算失败，兜底端口照样给 Rust 侧去试；
    /// 真连不上时 Rust 侧会如实报错。
    ///
    /// 前提：Info.plist 要有 NSLocalNetworkUsageDescription 和
    /// NSBonjourServices（_remotepairing._tcp），否则 Bonjour 查不到
    /// （系统会直接拒绝浏览），只能靠兜底端口。
    @MainActor
    static func endpoints(host: String = targetIP) async -> [Endpoint] {
        let mine = ownAddresses
        var found = await RemotePairingBrowser().run(timeout: 2.5, settle: 0.4)
            .filter { !mine.isDisjoint(with: $0.hosts) }

        // 没广播、且已知端口都连不上时，再多等一轮：
        // 隧道刚开时手机可能还没来得及广播自己的端口。
        if found.isEmpty, isTunnelActive,
           await allRefused([lastKnownPort].compactMap { $0 } + usualPorts, host: host) {
            logger.info("已知配对端口都拒绝连接，再查一轮 Bonjour 广播")
            found = await RemotePairingBrowser().run(timeout: 6, settle: 0.6)
                .filter { !mine.isDisjoint(with: $0.hosts) }
        }

        var result: [Endpoint] = []
        var seen = Set<Int>()
        func add(_ port: Int, identifier: String? = nil, authTag: String? = nil) {
            guard port > 0, seen.insert(port).inserted else { return }
            result.append(Endpoint(host: host, port: port, identifier: identifier, authTag: authTag))
        }
        for service in found {
            add(service.port, identifier: service.identifier, authTag: service.authTag)
        }
        if let first = found.first { lastKnownPort = first.port }
        if let lastKnownPort { add(lastKnownPort) }
        usualPorts.forEach { add($0) }

        if found.isEmpty {
            logger.info("Bonjour 没查到远程配对服务，用常用端口兜底")
        } else {
            logger.info("远程配对服务广播端口：\(found.map { String($0.port) }.joined(separator: ","), privacy: .public)")
        }
        return result
    }

    /// 给定端口是不是全都“立刻拒绝连接”。
    /// 连得上、或慢到超时，都不算拒绝（可能正是要找的服务）。
    private static func allRefused(_ ports: [Int], host: String) async -> Bool {
        for port in ports {
            if await !refuses(port, host: host) { return false }
        }
        return true
    }

    private static func refuses(_ port: Int, host: String) async -> Bool {
        await withCheckedContinuation { continuation in
            let answer = RefusalAnswer()
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                continuation.resume(returning: false)
                return
            }
            DispatchQueue.global(qos: .utility).async {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
                inet_pton(AF_INET, host, &address.sin_addr)
                _ = fcntl(fd, F_SETFL, O_NONBLOCK)
                let rc = withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
                if rc == 0 {
                    close(fd)
                    answer.give(false, to: continuation)
                    return
                }
                if errno != EINPROGRESS {
                    let refused = errno == ECONNREFUSED
                    close(fd)
                    answer.give(refused, to: continuation)
                    return
                }
                var waiting = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = poll(&waiting, 1, 2000)
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                if ready == 1 {
                    getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size)
                }
                close(fd)
                answer.give(ready == 1 && error == ECONNREFUSED, to: continuation)
            }
        }
    }

    /// 只答一次的续体守卫（connect 的几条路径都可能抢着回答）。
    private final class RefusalAnswer: @unchecked Sendable {
        private let lock = NSLock()
        private var given = false
        func give(_ value: Bool, to continuation: CheckedContinuation<Bool, Never>) {
            lock.lock()
            defer { lock.unlock() }
            guard !given else { return }
            given = true
            continuation.resume(returning: value)
        }
    }
}

// MARK: - Bonjour 浏览 _remotepairing._tcp

/// 一条 `_remotepairing._tcp` 广播。
private struct RemotePairingService: Sendable {
    let port: Int
    let identifier: String?
    let authTag: String?
    var hosts: [String] = []
}

/// 浏览 `_remotepairing._tcp` 并解析每条广播的端口与 TXT 记录。
/// 本机也会广播自己，靠 hosts 与本机地址比对筛出来。
/// 照 AltLoad RemotePairingPort 里的 RemotePairingBrowser 改写。
@MainActor
private final class RemotePairingBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var pending: [NetService] = []
    private var found: [RemotePairingService] = []
    private var continuation: CheckedContinuation<[RemotePairingService], Never>?
    private var settle: TimeInterval?

    /// 浏览最多 `timeout` 秒；给了 `settle` 时，本机自己的广播一到，
    /// 再等 settle 秒就提前结束，不用等满。
    func run(timeout: TimeInterval, settle: TimeInterval? = nil) async -> [RemotePairingService] {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            self.settle = settle
            browser.delegate = self
            browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.finish()
            }
        }
    }

    private func finish() {
        guard let continuation else { return }
        self.continuation = nil
        browser.stop()
        pending.forEach { $0.stop() }
        pending.removeAll()
        continuation.resume(returning: found)
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        MainActor.assumeIsolated {
            pending.append(service)
            service.delegate = self
            service.resolve(withTimeout: 2)
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { finish() }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            let hosts = Self.ipv4(sender)
            guard sender.port > 0,
                  !found.contains(where: { $0.port == sender.port && $0.hosts == hosts }) else { return }
            var identifier: String?
            var authTag: String?
            if let data = sender.txtRecordData() {
                let txt = NetService.dictionary(fromTXTRecord: data)
                identifier = txt["identifier"].flatMap { String(data: $0, encoding: .utf8) }
                authTag = txt["authTag"].flatMap { String(data: $0, encoding: .utf8) }
            }
            found.append(RemotePairingService(port: sender.port, identifier: identifier, authTag: authTag, hosts: hosts))
            if let settle, !LoopbackCheck.ownAddresses.isDisjoint(with: hosts) {
                DispatchQueue.main.asyncAfter(deadline: .now() + settle) { [weak self] in self?.finish() }
            }
        }
    }

    private static func ipv4(_ service: NetService) -> [String] {
        (service.addresses ?? []).compactMap { data in
            data.withUnsafeBytes { raw -> String? in
                guard let addr = raw.bindMemory(to: sockaddr.self).baseAddress,
                      addr.pointee.sa_family == sa_family_t(AF_INET) else { return nil }
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(addr, socklen_t(data.count), &host, socklen_t(host.count),
                                  nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                return String(cString: host)
            }
        }
    }
}
