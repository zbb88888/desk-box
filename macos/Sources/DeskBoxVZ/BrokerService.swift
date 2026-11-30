import CryptoKit
import Foundation

/// Credential Broker（INV-03）：token 只放宿主；只对 allowlisted host 加注 Authorization 头。
public struct CredentialBroker: Sendable {
    /// host -> "Bearer xxx" 格式的注入 value。
    public let tokenByHost: [String: String]

    public init(tokenByHost: [String: String]) { self.tokenByHost = tokenByHost }

    public static func load(from url: URL) -> CredentialBroker {
        guard FileManager.default.isReadableFile(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let map = try? JSONDecoder().decode([String: String].self, from: data) else {
            return CredentialBroker(tokenByHost: [:])
        }
        return CredentialBroker(tokenByHost: map)
    }

    /// Returns headers to inject; sneaky host mismatch 不会被 token 触碰。
    public func authorizationHeader(forHost host: String) -> String? {
        tokenByHost[host.lowercased()]
    }
}

public struct BrokerFetchReport: Sendable, Equatable {
    public let url: URL
    public let statusCode: Int
    public let contentType: String?
    public let bytes: UInt64
    public let sha256Hex: String
    public let truncated: Bool
    public let decision: String

    public init(url: URL, statusCode: Int, contentType: String?, bytes: UInt64, sha256Hex: String, truncated: Bool, decision: String) {
        self.url = url
        self.statusCode = statusCode
        self.contentType = contentType
        self.bytes = bytes
        self.sha256Hex = sha256Hex
        self.truncated = truncated
        self.decision = decision
    }
}

public enum BrokerError: Error, Equatable, CustomStringConvertible {
    case policyDenied(String)
    case badStatus(Int)
    /// M72：跳转的目标没有通过策略（跳转后的每一个目标都要重新过策略门）。
    case redirectDenied(String)
    /// M72：跳转次数超过上限，或者 3xx 应答没有可用的 Location。
    case redirectInvalid(String)

    public var description: String {
        switch self {
        case .policyDenied(let r): return "broker 拒绝出站: \(r)"
        case .badStatus(let s): return "broker 非 2xx: \(s)"
        case .redirectDenied(let r): return "broker 拒绝跟随跳转: \(r)"
        case .redirectInvalid(let r): return "broker 无法跟随跳转: \(r)"
        }
    }
}

/// M72：不让 URLSession 自己跟随跳转——3xx 应答原样交回，由 BrokerService 逐跳过策略门。
private final class NoAutoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public actor BrokerService {
    private let policy: BrokerPolicy
    private let credentials: CredentialBroker
    private let session: URLSession
    private let resolver: @Sendable (String) -> [String]
    /// M73：只在这些 scheme 上注入凭据。策略文件可以放行 `http`（明文）；
    /// 此前只要主机名对得上就注入——长期凭据会在明文连接上发出去。
    private let credentialSchemes: Set<String>

    /// 一次 fetch 最多跟随的跳转次数。
    public static let maxRedirects = 5

    /// - Parameters:
    ///   - configuration: 仅测试用——注入自定义的 URLSession 配置。缺省是一份**不落任何状态**的配置。
    ///   - resolver: 仅测试用——替换 DNS 解析。
    ///   - credentialSchemes: 仅测试用——本地的测试服务只有明文 HTTP。
    ///
    /// M72：此前用的是 `URLSession.shared`：
    /// - 它**自动跟随跳转**，而策略门只看最初的 URL——allowlist 里的任何一个主机只要能发出 3xx，
    ///   就能把请求带到 allowlist 之外，包括宿主的环回 / 内网地址（M19 的 DNS rebinding 防线也被绕过），
    ///   应答内容照样回给沙箱；
    /// - 它带着进程级的 cookie、缓存与凭据存储：一台沙箱的请求留下的 cookie 会被带进另一台（另一个凭据域）的请求里。
    public init(policy: BrokerPolicy, credentials: CredentialBroker,
                configuration: URLSessionConfiguration? = nil,
                resolver: (@Sendable (String) -> [String])? = nil,
                credentialSchemes: Set<String> = ["https"]) {
        self.credentialSchemes = credentialSchemes
        self.policy = policy
        self.credentials = credentials
        let config = configuration ?? BrokerService.isolatedConfiguration()
        self.session = URLSession(configuration: config)
        self.resolver = resolver ?? { BrokerService.resolveAddresses(host: $0) }
    }

    /// 不带 cookie、缓存、凭据存储的会话配置。
    public static func isolatedConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        return config
    }

    /// 策略门（fail-closed）。M19：先解析域名，把地址一并交给策略判定，
    /// 防止 allowlist 内域名被 DNS rebinding 到私网 / 环回。
    private func gate(_ url: URL) -> BrokerPolicy.BrokerDecision {
        let resolved = url.host.map { resolver($0) } ?? []
        return policy.decision(for: url, resolvedAddresses: resolved.isEmpty ? nil : resolved)
    }

    public func fetch(_ url: URL) async throws -> (data: Data, report: BrokerFetchReport) {
        // 1) 最初的目标过策略门。
        let decision = gate(url)
        guard decision.isAllowed else {
            if case .deny(let reason) = decision { throw BrokerError.policyDenied(reason) }
            throw BrokerError.policyDenied("denied")
        }
        var current = url
        var hops = 0
        let delegate = NoAutoRedirect()
        while true {
            // 2) 注凭据：按**这一跳**的主机取；上一跳的凭据不会被带到下一跳。绝不写入磁盘 / 日志。
            var request = URLRequest(url: current)
            request.timeoutInterval = 15
            request.httpShouldHandleCookies = false
            if let scheme = current.scheme?.lowercased(), credentialSchemes.contains(scheme),
               let host = current.host?.lowercased(), let bearer = credentials.authorizationHeader(forHost: host) {
                request.setValue(bearer, forHTTPHeaderField: "Authorization")
            }
            // 3) 拉取。边收边数：超过上限就停，不把超大的应答整个读进内存。
            let cap = policy.maxResponseBytes
            let (bytes, response) = try await session.bytes(for: request, delegate: delegate)
            guard let http = response as? HTTPURLResponse else { throw BrokerError.badStatus(-1) }

            // 4) 跳转：新目标重新过策略门（威胁模型 §6-4）。
            if (300..<400).contains(http.statusCode), http.statusCode != 304 {
                bytes.task.cancel()
                hops += 1
                guard hops <= Self.maxRedirects else {
                    throw BrokerError.redirectInvalid("跳转超过 \(Self.maxRedirects) 次")
                }
                guard let location = http.value(forHTTPHeaderField: "Location"),
                      let next = URL(string: location, relativeTo: current)?.absoluteURL,
                      next.host != nil else {
                    throw BrokerError.redirectInvalid("\(http.statusCode) 应答没有可用的 Location")
                }
                let nextDecision = gate(next)
                guard nextDecision.isAllowed else {
                    // 只报主机名：Location 的路径 / 查询串可能带着对端塞进来的内容。
                    var reason = "denied"
                    if case .deny(let r) = nextDecision { reason = r }
                    throw BrokerError.redirectDenied("\(current.host ?? "?") → \(next.host ?? "?")：\(reason)")
                }
                current = next
                continue
            }
            guard (200..<300).contains(http.statusCode) else {
                bytes.task.cancel()
                throw BrokerError.badStatus(http.statusCode)
            }
            var body = Data()
            var truncated = false
            // 已知长度超过上限：一个字节都不用多读。
            if http.expectedContentLength > 0, UInt64(http.expectedContentLength) <= cap {
                body.reserveCapacity(Int(http.expectedContentLength))
            }
            for try await byte in bytes {
                if UInt64(body.count) >= cap {
                    truncated = true
                    bytes.task.cancel()
                    break
                }
                body.append(byte)
            }
            let report = BrokerFetchReport(
                url: current, statusCode: http.statusCode,
                contentType: http.value(forHTTPHeaderField: "Content-Type"),
                bytes: UInt64(body.count), sha256Hex: BrokerService.sha256Hex(body), truncated: truncated,
                decision: "allow"
            )
            return (body, report)
        }
    }
}

extension BrokerService {
    /// 解析 host 的全部 A/AAAA 记录（返回字符串形式）。解析失败返回空数组。
    static func resolveAddresses(host: String) -> [String] {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0 else { return [] }
        defer { freeaddrinfo(result) }
        var addresses: [String] = []
        var cursor = result
        while let info = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen,
                           &buffer, socklen_t(buffer.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                let text = String(cString: buffer)
                if !addresses.contains(text) { addresses.append(text) }
            }
            cursor = info.pointee.ai_next
        }
        return addresses
    }

    static func sha256Hex(_ data: Data) -> String {
        var hasher = CryptoKit.SHA256()
        hasher.update(data: data)
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
