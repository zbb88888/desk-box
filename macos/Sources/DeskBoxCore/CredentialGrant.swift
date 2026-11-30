import Foundation

/// Grant 的主体（架构 §5.3：绑定用户、工作区、sandbox、Agent）。
public struct Principal: Sendable, Codable, Equatable, Hashable {
    public let userID: UserID
    public let workspaceID: WorkspaceID
    public let sandboxID: SandboxID
    public let agentID: AgentID

    public init(userID: UserID, workspaceID: WorkspaceID, sandboxID: SandboxID, agentID: AgentID) {
        self.userID = userID
        self.workspaceID = workspaceID
        self.sandboxID = sandboxID
        self.agentID = agentID
    }
}

/// 凭据注入形态。Grant 只引用逻辑凭据，不承载真实值（架构 §5.3）。
public enum InjectionForm: Sendable, Codable, Equatable, Hashable {
    /// 只允许目标级联网，不注入任何凭据。
    case none
    case bearer
    case apiHeader(name: String)
}

public struct NetworkTarget: Sendable, Codable, Equatable {
    public let scheme: String
    public let host: String
    public let port: UInt16?
    public let method: String
    public let path: String

    public init(scheme: String, host: String, port: UInt16?, method: String, path: String) {
        self.scheme = scheme.lowercased()
        var normalizedHost = host.lowercased()
        while normalizedHost.hasSuffix(".") { normalizedHost.removeLast() }
        self.host = normalizedHost
        self.port = port
        self.method = method.uppercased()
        self.path = path.isEmpty ? "/" : path
    }

    /// M70：解码也走规范化。合成的 `Decodable` 直接给属性赋值，从 JSON 来的 target 会带着大写的 host /
    /// 小写的 method 进入匹配。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(scheme: try c.decode(String.self, forKey: .scheme),
                  host: try c.decode(String.self, forKey: .host),
                  port: try c.decodeIfPresent(UInt16.self, forKey: .port),
                  method: try c.decode(String.self, forKey: .method),
                  path: try c.decode(String.self, forKey: .path))
    }
}

/// M70：grant 的 path 范围判定。
///
/// 此前是 `target.path.hasPrefix(pathPrefix)`——纯字符串前缀：
/// - `/repos/acme` 的 grant 同样放行 `/repos/acme-evil/…`（不在段边界上）；
/// - `/v1/public/../admin` 以 `/v1/public` 开头，而服务器会把它解析成 `/v1/admin`；
///   `%2e%2e`、`%2f`、反斜杠、重复的斜杠同理——宿主看到的字符串与对端最终访问的路径不是一回事。
/// 凭据是按这个判定注入的：判定放宽一分，凭据就多发给一类请求。
public enum GrantPathPolicy {
    /// 可以用来做范围判定的路径：去掉 query / fragment 之后的部分。
    /// 含有任何「不同实现解析结果可能不同」的成分时返回 nil——按歧义处理，不猜。
    public static func canonicalPath(_ raw: String) -> String? {
        var path = raw
        if let cut = path.firstIndex(where: { $0 == "?" || $0 == "#" }) { path = String(path[..<cut]) }
        guard path.hasPrefix("/") else { return nil }
        guard !path.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F || $0 == "\\" }) else { return nil }
        let lower = path.lowercased()
        for encoded in ["%2e", "%2f", "%5c", "%00", "%25"] where lower.contains(encoded) { return nil }
        // 段：不允许空段（重复的斜杠）与点段。结尾的一个斜杠是允许的。
        var segments = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        segments.removeFirst()                          // 开头的 "/" 之前的空串
        if segments.last == "" { segments.removeLast() } // 结尾的斜杠
        for segment in segments where segment.isEmpty || segment == "." || segment == ".." { return nil }
        return path
    }

    /// `path` 是否落在 `prefix` 的范围内：完全相同，或者在**段边界**上以它开头。两者都必须已经是 canonical 的。
    public static func isWithin(path: String, prefix: String) -> Bool {
        if prefix == "/" { return true }
        let base = prefix.hasSuffix("/") ? String(prefix.dropLast()) : prefix
        return path == base || path.hasPrefix(base + "/")
    }
}

/// CredentialGrant（架构 §5.3、威胁模型 §6）。
/// 同时绑定主体、scheme、host、有效端口、method、path、注入形态与期限；
/// 撤销/过期/suspend 后默认失效（由使用方在评估时传入当前时间与主体）。
public struct CredentialGrant: Sendable, Codable, Equatable, Identifiable {
    public let id: GrantID
    public let subject: Principal
    public let scheme: String
    public let host: String
    public let port: UInt16?
    public let method: String
    public let pathPrefix: String
    public let injection: InjectionForm
    public let issuedAt: Date
    public let expiresAt: Date
    public let maxUses: Int?
    public let rateLimitPerMinute: Int?

    /// 建構即规范化与校验；非法 grant 不存在（威胁模型 §6-2 的结构性保证）。
    public init(
        id: GrantID,
        subject: Principal,
        scheme: String,
        host: String,
        port: UInt16?,
        method: String,
        pathPrefix: String,
        injection: InjectionForm,
        issuedAt: Date,
        expiresAt: Date,
        maxUses: Int? = nil,
        rateLimitPerMinute: Int? = nil
    ) throws {
        let normalizedScheme = scheme.lowercased()
        var normalizedHost = host.lowercased()
        while normalizedHost.hasSuffix(".") { normalizedHost.removeLast() }
        guard !normalizedScheme.isEmpty, !normalizedHost.isEmpty else {
            throw SandboxFailure(.grantInvalid, "scheme/host 不能为空")
        }
        guard normalizedHost.range(of: #"^[a-z0-9._-]+$"#, options: .regularExpression) != nil
            || normalizedHost.range(of: #"^[0-9a-f:.\[\]%]+$"#, options: .regularExpression) != nil
        else {
            throw SandboxFailure(.grantInvalid, "host 含非法字符：\(host)")
        }
        guard pathPrefix.hasPrefix("/") else {
            throw SandboxFailure(.grantInvalid, "pathPrefix 必须以 / 开头：\(pathPrefix)")
        }
        // M70：前缀本身也不能带歧义成分，也不能带 query / fragment（那样它永远匹配不上，等于一条写错的 grant）。
        guard GrantPathPolicy.canonicalPath(pathPrefix) == pathPrefix else {
            throw SandboxFailure(.grantInvalid, "pathPrefix 含有点段、重复斜杠、编码的分隔符或 query：\(pathPrefix)")
        }
        guard expiresAt > issuedAt else {
            throw SandboxFailure(.grantInvalid, "expiresAt 必须晚于 issuedAt")
        }
        if case .apiHeader(let name) = injection {
            guard !name.isEmpty, name.range(of: #"^[A-Za-z0-9-]+$"#, options: .regularExpression) != nil else {
                throw SandboxFailure(.grantInvalid, "非法 header 名：\(name)")
            }
        }
        self.id = id
        self.subject = subject
        self.scheme = normalizedScheme
        self.host = normalizedHost
        self.port = port
        self.method = method.uppercased()
        self.pathPrefix = pathPrefix
        self.injection = injection
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.maxUses = maxUses
        self.rateLimitPerMinute = rateLimitPerMinute
    }

    /// 单 grant 匹配。redirect 后的新目标必须重新评估（威胁模型 §6-4），
    /// 因此匹配不包含跨请求状态；次数/速率限制由 Broker 单独跟踪。
    public func matches(_ target: NetworkTarget, for subject: Principal, at now: Date) -> Decision {
        guard now >= issuedAt else {
            return .error(.grantNotYetValid, "grant 尚未生效，状态按不明处理")
        }
        guard now < expiresAt else {
            return .deny(.grantExpired, "grant 已过期")
        }
        guard subject == self.subject else {
            return .deny(.grantSubjectMismatch, "grant 不属于当前 user/workspace/sandbox/agent")
        }
        guard target.scheme == scheme else {
            return .deny(.grantTargetMismatch, "scheme 不匹配：\(target.scheme) != \(scheme)")
        }
        guard target.host == host else {
            return .deny(.grantTargetMismatch, "host 不匹配：\(target.host) != \(host)")
        }
        let targetPort = target.port ?? Self.defaultPort(for: target.scheme)
        let grantPort = port ?? Self.defaultPort(for: scheme)
        guard targetPort == grantPort else {
            return .deny(.grantTargetMismatch, "端口不匹配")
        }
        guard method == "*" || target.method == method else {
            return .deny(.grantTargetMismatch, "method 不匹配：\(target.method) != \(method)")
        }
        // M70：先把目标路径规范化（有歧义就拒绝），再在段边界上判定范围。
        guard let path = GrantPathPolicy.canonicalPath(target.path) else {
            return .deny(.grantTargetMismatch, "path 含有点段、重复斜杠或编码的分隔符，无法确定它实际指向哪里：\(target.path)")
        }
        guard GrantPathPolicy.isWithin(path: path, prefix: pathPrefix) else {
            return .deny(.grantTargetMismatch, "path 越界：\(target.path) 不在 \(pathPrefix) 内")
        }
        return .allow()
    }

    /// M70：解码也走上面那个校验并规范化的构造器。合成的 `Decodable` 直接给属性赋值——
    /// 从 JSON 来的 grant 可以是 `pathPrefix: ""`（匹配一切路径）、过期时间早于签发时间、非法的 header 名……
    ///「非法 grant 不存在」这条结构性保证只对代码里构造的 grant 成立。
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do {
            try self.init(
                id: try c.decode(GrantID.self, forKey: .id),
                subject: try c.decode(Principal.self, forKey: .subject),
                scheme: try c.decode(String.self, forKey: .scheme),
                host: try c.decode(String.self, forKey: .host),
                port: try c.decodeIfPresent(UInt16.self, forKey: .port),
                method: try c.decode(String.self, forKey: .method),
                pathPrefix: try c.decode(String.self, forKey: .pathPrefix),
                injection: try c.decode(InjectionForm.self, forKey: .injection),
                issuedAt: try c.decode(Date.self, forKey: .issuedAt),
                expiresAt: try c.decode(Date.self, forKey: .expiresAt),
                maxUses: try c.decodeIfPresent(Int.self, forKey: .maxUses),
                rateLimitPerMinute: try c.decodeIfPresent(Int.self, forKey: .rateLimitPerMinute))
        } catch let failure as SandboxFailure {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "非法的 grant：\(failure)"))
        }
    }

    public static func defaultPort(for scheme: String) -> UInt16? {
        switch scheme.lowercased() {
        case "http": return 80
        case "https": return 443
        case "ssh": return 22
        default: return nil
        }
    }
}

/// 多 grant 解析（威胁模型 §6-6）：相同请求匹配多个互不等价 grant 时拒绝。
public enum GrantResolver {
    public struct Resolution: Sendable, Equatable {
        public let decision: Decision
        public let grant: CredentialGrant?
    }

    public static func resolve(
        grants: [CredentialGrant],
        target: NetworkTarget,
        subject: Principal,
        at now: Date
    ) -> Resolution {
        var matched: [CredentialGrant] = []
        var sawExpired = false
        for grant in grants {
            let decision = grant.matches(target, for: subject, at: now)
            if decision.isAllowed {
                matched.append(grant)
            }
            if decision.reasonCode == .grantExpired {
                sawExpired = true
            }
        }
        guard !matched.isEmpty else {
            if sawExpired {
                return Resolution(decision: .deny(.grantExpired, "目标仅由已过期 grant 覆盖"), grant: nil)
            }
            return Resolution(decision: .deny(.grantNotFound, "没有允许该目标的 grant"), grant: nil)
        }
        let first = matched[0]
        let distinctBindings = Set(matched.map { BindingKey($0) })
        guard distinctBindings.count == 1 else {
            return Resolution(decision: .deny(.grantAmbiguous, "多个互不等价 grant 同时匹配，按歧义拒绝"), grant: nil)
        }
        return Resolution(decision: .allow(), grant: first)
    }

    private struct BindingKey: Hashable {
        let subject: Principal
        let scheme: String
        let host: String
        let port: UInt16?
        let method: String
        let pathPrefix: String
        let injection: InjectionForm

        init(_ grant: CredentialGrant) {
            subject = grant.subject
            scheme = grant.scheme
            host = grant.host
            port = grant.port
            method = grant.method
            pathPrefix = grant.pathPrefix
            injection = grant.injection
        }
    }
}
