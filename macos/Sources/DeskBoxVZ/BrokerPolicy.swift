import Foundation

/// Egress Broker 策略（docs/design/m2-3-network-credential-broker.md，INV-03/INV-04）。
/// 读取失败即默认拒。任何域不在 allowlist 或未启用 HTTPS 都被拒。
public struct BrokerPolicy: Sendable, Equatable, Codable {
    public let allowedHosts: [String]
    public let allowedSchemes: [String]
    public let maxResponseBytes: UInt64
    /// M77：允许的端口。缺省（策略文件里不写）= 只允许 scheme 的缺省端口（https 443、http 80）。
    /// 此前 allowlist 只看主机名：放行了 `example.com`，就等于放行了它的每一个端口——
    /// 同一台主机上别的服务（管理端口、内部 API）也在其中。
    public let allowedPorts: [Int]?

    public init(allowedHosts: [String], allowedSchemes: [String] = ["https"], maxResponseBytes: UInt64 = 65_536,
                allowedPorts: [Int]? = nil) {
        self.allowedHosts = allowedHosts
        self.allowedSchemes = allowedSchemes
        self.maxResponseBytes = maxResponseBytes
        self.allowedPorts = allowedPorts
    }

    /// scheme 的缺省端口。
    public static func defaultPort(forScheme scheme: String) -> Int? {
        switch scheme {
        case "https": return 443
        case "http": return 80
        default: return nil
        }
    }

    public static func load(from url: URL) throws -> BrokerPolicy {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw BrokerPolicyError.fileMissing(url.path)
        }
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(BrokerPolicy.self, from: data)
    }

    public func decision(for url: URL) -> BrokerDecision {
        decision(for: url, resolvedAddresses: nil)
    }

    /// M19：允许调用方把 DNS 解析结果一并送进来。只要**任一**解析地址落在
    /// 私网/环回/链路本地/未指定地址，就拒绝——这是 DNS rebinding 的防线：
    /// allowlist 里的域名被投毒后不能直接打宿主内网。
    public func decision(for url: URL, resolvedAddresses: [String]?) -> BrokerDecision {
        guard let scheme = url.scheme?.lowercased(),
              allowedSchemes.contains(scheme) else {
            return .deny(reason: "scheme 不允许")
        }
        guard let host = url.host?.lowercased(), !host.isEmpty else {
            return .deny(reason: "host 缺失")
        }
        guard allowedHosts.contains(host) else {
            return .deny(reason: "host 不在 allowlist: \(host)")
        }
        // M77：URL 里的用户名 / 密码（`https://user:pass@host/`）。网络库会把它变成一条 Authorization 头发出去——
        // 沙箱借此可以在宿主的出站请求里塞进任意的 Basic 凭据，覆盖掉 broker 本来要注入的那一条。
        guard url.user == nil, url.password == nil else {
            return .deny(reason: "URL 不允许带用户名 / 密码")
        }
        // M77：端口。
        let defaultPort = Self.defaultPort(forScheme: scheme)
        guard let port = url.port ?? defaultPort else {
            return .deny(reason: "端口不明")
        }
        let permitted = allowedPorts ?? defaultPort.map { [$0] } ?? []
        guard permitted.contains(port) else {
            return .deny(reason: "端口不允许: \(port)")
        }
        if let addresses = resolvedAddresses, !addresses.isEmpty {
            for address in addresses where Self.isPrivateOrLoopback(address) {
                return .deny(reason: "解析地址落在私网/环回: \(address)")
            }
        }
        return .allow
    }

    /// IPv4 / IPv6 统一入口（用于把解析结果直接丢进来）。
    public static func isPrivateOrLoopback(_ address: String) -> Bool {
        address.contains(":") ? isPrivateOrLoopbackIPv6(address) : isPrivateOrLoopbackIPv4(address)
    }

    /// M73：按**字节**判定，不按字符串。无法解析成地址的输入一律按「不可出站」处理（fail-closed）。
    public static func isPrivateOrLoopbackIPv4(_ address: String) -> Bool {
        var parsed = in_addr()
        guard inet_pton(AF_INET, address, &parsed) == 1 else { return true }
        let value = UInt32(bigEndian: parsed.s_addr)
        return isNonPublicIPv4(UInt8(value >> 24), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF))
    }

    private static func isNonPublicIPv4(_ a: UInt8, _ b: UInt8, _ c: UInt8) -> Bool {
        if a == 0 { return true }                              // 0.0.0.0/8（未指定 / 本网络）
        if a == 10 { return true }                             // 10/8
        if a == 127 { return true }                            // 环回
        if a == 169 && b == 254 { return true }                // 链路本地 + 云 metadata
        if a == 172 && (16...31).contains(b) { return true }   // 172.16/12
        if a == 192 && b == 168 { return true }                // 192.168/16
        if a == 100 && (64...127).contains(b) { return true }  // 100.64/10 CGNAT
        if a == 192 && b == 0 && c == 0 { return true }        // 192.0.0.0/24 IETF 协议分配
        if a == 198 && (b == 18 || b == 19) { return true }    // 198.18/15 基准测试
        if a >= 224 { return true }                            // 组播 / 保留 / 广播
        return false
    }

    /// M73：此前是字符串前缀判断——
    /// - 链路本地只认 `fe80` 开头，而 fe80::/10 一直到 `febf`；
    /// - 环回只认写成 `::1` 的；
    /// - IPv4-mapped 只认点分写法（`::ffff:127.0.0.1`），同一个地址写成 `::ffff:7f00:1` 就放行；
    /// - 其它内嵌 IPv4 的形式（IPv4-compatible、NAT64、6to4）完全不看。
    public static func isPrivateOrLoopbackIPv6(_ address: String) -> Bool {
        // 去掉 zone id（fe80::1%en0）。
        let bare = address.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? address
        var parsed = in6_addr()
        guard inet_pton(AF_INET6, bare, &parsed) == 1 else { return true }
        let b = withUnsafeBytes(of: &parsed) { Array($0) }
        func embedded(_ offset: Int) -> Bool { isNonPublicIPv4(b[offset], b[offset + 1], b[offset + 2]) }
        let zero = { (range: Range<Int>) in b[range].allSatisfy { $0 == 0 } }
        if zero(0..<16) { return true }                                     // ::
        if zero(0..<15) && b[15] == 1 { return true }                       // ::1
        if zero(0..<10) && b[10] == 0xFF && b[11] == 0xFF { return embedded(12) }   // ::ffff:a.b.c.d（IPv4-mapped）
        if zero(0..<12) { return embedded(12) }                             // ::a.b.c.d（IPv4-compatible，已废弃）
        if b[0] == 0x00 && b[1] == 0x64 && b[2] == 0xFF && b[3] == 0x9B && zero(4..<12) { return embedded(12) }  // 64:ff9b::/96 NAT64
        if b[0] == 0x20 && b[1] == 0x02 { return embedded(2) }              // 2002::/16 6to4
        if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return true }            // fe80::/10 链路本地
        if b[0] == 0xFE && (b[1] & 0xC0) == 0xC0 { return true }            // fec0::/10 站点本地（已废弃）
        if (b[0] & 0xFE) == 0xFC { return true }                            // fc00::/7 ULA
        if b[0] == 0xFF { return true }                                     // ff00::/8 组播
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x0D && b[3] == 0xB8 { return true }  // 2001:db8::/32 文档用
        if b[0] == 0x20 && b[1] == 0x01 && b[2] == 0x00 && b[3] == 0x00 { return true }  // 2001::/32 Teredo
        return false
    }

    public enum BrokerPolicyError: Error, Equatable, CustomStringConvertible {
        case fileMissing(String)
        public var description: String {
            switch self {
            case .fileMissing(let p): return "broker policy 缺失: \(p)"
            }
        }
    }

    public enum BrokerDecision: Sendable, Equatable {
        case allow
        case deny(reason: String)

        public var isAllowed: Bool { self == .allow }
    }
}
