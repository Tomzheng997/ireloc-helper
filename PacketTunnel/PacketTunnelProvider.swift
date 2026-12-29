import Foundation
import Network
import NetworkExtension

/// PacketTunnel DNS 拦截扩展（iOS 16+）
///
/// 设计：只把虚拟 DNS 服务器 10.0.0.1/32 路由进隧道，系统 DNS 指向
/// 10.0.0.1，因此隧道内理论上只会收到发往 10.0.0.1:53 的 UDP DNS 包，
/// 不接管其他流量（includedRoutes 只有一条 /32）。
///
/// - 命中拦截名单（缺省 gs-loc.apple.com / gs-loc-cn.apple.com，
///   或域名包含 "gs-loc"）的查询直接回 NXDOMAIN，阻断 Wi-Fi 定位
///   回弹所依赖的 gs-loc 解析；每次拦截写 App Group 日志与计数。
/// - 其余 DNS 查询经 NWConnection UDP 转发到上游 223.5.5.5:53
///   （失败/超时备用 8.8.8.8），响应包回 IP/UDP 头写回隧道。
/// - 非 DNS 包直接丢弃。
///
/// 与主 App 共享状态（App Group UserDefaults）：
/// - "vpn.blocklist"      [String] 拦截名单（主 App 可改，缺省见下）
/// - "vpn.interceptLog"   [String] 最近 200 条 "Unix时间戳|域名|NXDOMAIN"
/// - "vpn.interceptCount" Int      累计拦截次数
final class PacketTunnelProvider: NEPacketTunnelProvider {

    // MARK: - 常量

    private static let appGroup = "group.com.zailang.irelochelper"
    private static let tunnelRemoteAddress = "10.0.0.1"
    private static let tunnelLocalAddress = "10.0.0.2"
    private static let defaultBlocklist = ["gs-loc.apple.com", "gs-loc-cn.apple.com"]
    private static let upstreamServers = ["223.5.5.5", "8.8.8.8"]
    private static let upstreamTimeout: TimeInterval = 3
    private static let maxLogEntries = 200

    private var sharedDefaults: UserDefaults? {
        UserDefaults(suiteName: Self.appGroup)
    }

    // MARK: - 隧道生命周期

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: Self.tunnelRemoteAddress)

        let ipv4 = NEIPv4Settings(addresses: [Self.tunnelLocalAddress],
                                  subnetMasks: ["255.255.255.255"])
        // 只路由虚拟 DNS 服务器本身，其他流量不进隧道
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: Self.tunnelRemoteAddress,
                        subnetMask: "255.255.255.255")
        ]
        settings.ipv4Settings = ipv4

        let dns = NEDNSSettings(servers: [Self.tunnelRemoteAddress])
        dns.matchDomains = [""] // 全部域名走这个 DNS
        settings.dnsSettings = dns

        setTunnelNetworkSettings(settings) { [weak self] error in
            if let error {
                completionHandler(error)
                return
            }
            self?.readPacketsLoop()
            completionHandler(nil)
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason,
                             completionHandler: @escaping () -> Void) {
        appendLog(domain: "-", action: "STOP(\(reason.rawValue))")
        completionHandler()
    }

    // MARK: - 读包循环

    private func readPacketsLoop() {
        packetFlow.readPackets { [weak self] packets, _ in
            guard let self else { return }
            for packet in packets {
                // 每包独立处理，转发走异步，不阻塞读循环
                self.handlePacket(packet)
            }
            self.readPacketsLoop()
        }
    }

    // MARK: - 包处理

    private func handlePacket(_ packet: Data) {
        guard let parsed = ParsedPacket(packet) else { return } // 非 IPv4/UDP/53 直接丢弃
        guard let query = DNSQuery(parsed.dnsPayload) else { return }

        if isBlocked(domain: query.domain) {
            let response = query.nxdomainResponse()
            writeBack(dnsPayload: response, to: parsed)
            appendLog(domain: query.domain, action: "NXDOMAIN")
            incrementInterceptCount()
        } else {
            forward(query: parsed.dnsPayload, upstreamIndex: 0) { [weak self] response in
                guard let self, let response else { return }
                self.writeBack(dnsPayload: response, to: parsed)
            }
        }
    }

    private func isBlocked(domain: String) -> Bool {
        let host = domain.lowercased()
        if host.contains("gs-loc") { return true }
        let blocklist = (sharedDefaults?.stringArray(forKey: "vpn.blocklist")
                         ?? Self.defaultBlocklist)
        for entry in blocklist {
            let item = entry.lowercased().trimmingCharacters(in: .whitespaces)
            if item.isEmpty { continue }
            if host == item || host.hasSuffix("." + item) { return true }
        }
        return false
    }

    // MARK: - 上游转发

    /// UDP 转发到上游 DNS，超时/失败依次换备用服务器；全部失败回调 nil。
    private func forward(query: Data, upstreamIndex: Int,
                         completion: @escaping (Data?) -> Void) {
        guard upstreamIndex < Self.upstreamServers.count else {
            completion(nil)
            return
        }
        let server = Self.upstreamServers[upstreamIndex]
        let connection = NWConnection(host: NWEndpoint.Host(server),
                                      port: 53,
                                      using: .udp)
        let queue = DispatchQueue(label: "vpn.dns.forward.\(upstreamIndex)")
        var finished = false
        let lock = NSLock()

        // 只回调一次；失败时换下一个上游
        func finish(_ data: Data?) {
            lock.lock()
            if finished { lock.unlock(); return }
            finished = true
            lock.unlock()
            connection.cancel()
            if let data {
                completion(data)
            } else {
                self.forward(query: query, upstreamIndex: upstreamIndex + 1,
                             completion: completion)
            }
        }

        queue.asyncAfter(deadline: .now() + Self.upstreamTimeout) {
            finish(nil)
        }

        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                connection.send(content: query,
                                completion: .contentProcessed { error in
                    if error != nil { finish(nil) }
                })
                connection.receiveMessage { data, _, _, error in
                    if let data, !data.isEmpty {
                        finish(data)
                    } else if error != nil {
                        finish(nil)
                    }
                }
            case .failed, .cancelled:
                finish(nil)
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    // MARK: - 回包构造

    /// 把 DNS 响应包回 IPv4/UDP 头写回隧道：
    /// 源 10.0.0.1:53，目标为原查询的源 IP:源端口。
    private func writeBack(dnsPayload: Data, to original: ParsedPacket) {
        let packet = Self.buildIPv4UDPPacket(
            sourceIP: [10, 0, 0, 1],
            destinationIP: original.sourceIP,
            sourcePort: 53,
            destinationPort: original.sourcePort,
            payload: [UInt8](dnsPayload),
            identification: original.identification
        )
        packetFlow.writePackets([Data(packet)],
                                withProtocols: [NSNumber(value: AF_INET)])
    }

    private static func buildIPv4UDPPacket(sourceIP: [UInt8],
                                           destinationIP: [UInt8],
                                           sourcePort: UInt16,
                                           destinationPort: UInt16,
                                           payload: [UInt8],
                                           identification: UInt16) -> [UInt8] {
        let udpLength = 8 + payload.count
        let totalLength = 20 + udpLength
        var packet = [UInt8](repeating: 0, count: totalLength)

        // IPv4 头（20 字节，无选项）
        packet[0] = 0x45 // 版本 4，IHL 5
        packet[1] = 0    // DSCP/ECN
        packet[2] = UInt8((totalLength >> 8) & 0xFF)
        packet[3] = UInt8(totalLength & 0xFF)
        packet[4] = UInt8((identification >> 8) & 0xFF)
        packet[5] = UInt8(identification & 0xFF)
        packet[6] = 0x40 // DF，不分片
        packet[7] = 0
        packet[8] = 64   // TTL
        packet[9] = 17   // UDP
        // packet[10...11] 校验和稍后填
        packet[12] = sourceIP[0]; packet[13] = sourceIP[1]
        packet[14] = sourceIP[2]; packet[15] = sourceIP[3]
        packet[16] = destinationIP[0]; packet[17] = destinationIP[1]
        packet[18] = destinationIP[2]; packet[19] = destinationIP[3]
        let checksum = ipv4HeaderChecksum(Array(packet[0..<20]))
        packet[10] = UInt8((checksum >> 8) & 0xFF)
        packet[11] = UInt8(checksum & 0xFF)

        // UDP 头（校验和置 0，IPv4 下合法）
        packet[20] = UInt8((sourcePort >> 8) & 0xFF)
        packet[21] = UInt8(sourcePort & 0xFF)
        packet[22] = UInt8((destinationPort >> 8) & 0xFF)
        packet[23] = UInt8(destinationPort & 0xFF)
        packet[24] = UInt8((udpLength >> 8) & 0xFF)
        packet[25] = UInt8(udpLength & 0xFF)
        packet[26] = 0
        packet[27] = 0

        packet.replaceSubrange(28..<totalLength, with: payload)
        return packet
    }

    private static func ipv4HeaderChecksum(_ header: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < header.count {
            sum += UInt32(header[i]) << 8 | UInt32(header[i + 1])
            i += 2
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return UInt16(~sum & 0xFFFF)
    }

    // MARK: - 日志与计数（App Group 共享）

    private func appendLog(domain: String, action: String) {
        guard let defaults = sharedDefaults else { return }
        let entry = "\(Int(Date().timeIntervalSince1970))|\(domain)|\(action)"
        var log = defaults.stringArray(forKey: "vpn.interceptLog") ?? []
        log.append(entry)
        if log.count > Self.maxLogEntries {
            log.removeFirst(log.count - Self.maxLogEntries)
        }
        defaults.set(log, forKey: "vpn.interceptLog")
    }

    private func incrementInterceptCount() {
        guard let defaults = sharedDefaults else { return }
        defaults.set(defaults.integer(forKey: "vpn.interceptCount") + 1,
                     forKey: "vpn.interceptCount")
    }
}

// MARK: - IPv4/UDP 包解析

private struct ParsedPacket {
    let sourceIP: [UInt8]
    let sourcePort: UInt16
    let identification: UInt16
    let dnsPayload: Data

    /// 只接受 IPv4 + UDP + 目标端口 53，其余返回 nil（丢弃）
    init?(_ packet: Data) {
        let bytes = [UInt8](packet)
        guard bytes.count >= 20 else { return nil }
        guard bytes[0] >> 4 == 4 else { return nil }          // IPv4
        let ihl = Int(bytes[0] & 0x0F) * 4
        guard ihl >= 20, bytes.count >= ihl + 8 else { return nil }
        guard bytes[9] == 17 else { return nil }              // UDP

        let udpOffset = ihl
        let destinationPort = UInt16(bytes[udpOffset + 2]) << 8
            | UInt16(bytes[udpOffset + 3])
        guard destinationPort == 53 else { return nil }

        let udpLength = Int(UInt16(bytes[udpOffset + 4]) << 8
                            | UInt16(bytes[udpOffset + 5]))
        let payloadStart = udpOffset + 8
        let payloadEnd = min(bytes.count, udpOffset + max(udpLength, 8))
        guard payloadEnd > payloadStart else { return nil }

        self.sourceIP = Array(bytes[12..<16])
        self.sourcePort = UInt16(bytes[udpOffset]) << 8
            | UInt16(bytes[udpOffset + 1])
        self.identification = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        self.dnsPayload = Data(bytes[payloadStart..<payloadEnd])
    }
}

// MARK: - DNS 查询解析与 NXDOMAIN 响应

private struct DNSQuery {
    let domain: String
    private let transactionID: [UInt8]
    private let questionSection: [UInt8] // QNAME + QTYPE + QCLASS
    private let qdCount: UInt16

    init?(_ payload: Data) {
        let bytes = [UInt8](payload)
        guard bytes.count >= 12 else { return nil }
        // 只处理标准查询（QR=0，Opcode=0）
        guard bytes[2] & 0x80 == 0 else { return nil }
        let qd = UInt16(bytes[4]) << 8 | UInt16(bytes[5])
        guard qd >= 1 else { return nil }

        // 解析 QNAME labels（查询中无压缩指针）
        var labels: [String] = []
        var offset = 12
        while offset < bytes.count {
            let length = Int(bytes[offset])
            if length == 0 { offset += 1; break }
            guard length & 0xC0 == 0, // 指针不应出现在查询 QNAME
                  offset + 1 + length <= bytes.count else { return nil }
            let labelBytes = Array(bytes[(offset + 1)..<(offset + 1 + length)])
            labels.append(String(bytes: labelBytes, encoding: .utf8) ?? "")
            offset += 1 + length
        }
        guard !labels.isEmpty, offset + 4 <= bytes.count else { return nil }

        self.domain = labels.joined(separator: ".")
        self.transactionID = Array(bytes[0..<2])
        self.qdCount = qd
        self.questionSection = Array(bytes[12..<(offset + 4)])
    }

    /// NXDOMAIN 响应：复制 ID 与问题段，flags 0x8183
    /// （QR=1, RD/RA=1, RCODE=3），ANCOUNT/NSCOUNT/ARCOUNT 均为 0。
    func nxdomainResponse() -> Data {
        var response: [UInt8] = []
        response.reserveCapacity(12 + questionSection.count)
        response.append(contentsOf: transactionID)
        response.append(0x81)
        response.append(0x83)
        response.append(UInt8((qdCount >> 8) & 0xFF))
        response.append(UInt8(qdCount & 0xFF))
        response.append(contentsOf: [0, 0, 0, 0, 0, 0]) // AN/NS/AR = 0
        response.append(contentsOf: questionSection)
        return Data(response)
    }
}
