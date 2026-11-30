import XCTest
@testable import DeskBoxCore

/// M70：CredentialGrant 的 path 范围判定与解码。
final class GrantHardeningTests: XCTestCase {
    private let principal = Principal(userID: .new(), workspaceID: .new(), sandboxID: .new(), agentID: .new())
    private let now = Date()

    private func grant(prefix: String = "/repos/acme", method: String = "GET", port: UInt16? = 443,
                       injection: InjectionForm = .bearer, issuedOffset: TimeInterval = -1, expiresOffset: TimeInterval = 60) throws -> CredentialGrant {
        try CredentialGrant(id: .new(), subject: principal, scheme: "https", host: "api.example.com", port: port,
                            method: method, pathPrefix: prefix, injection: injection,
                            issuedAt: now.addingTimeInterval(issuedOffset), expiresAt: now.addingTimeInterval(expiresOffset))
    }

    private func target(_ path: String, method: String = "GET", port: UInt16? = 443, host: String = "api.example.com") -> NetworkTarget {
        NetworkTarget(scheme: "https", host: host, port: port, method: method, path: path)
    }

    // MARK: path

    func testPrefixMatchesOnlyOnSegmentBoundaries() throws {
        let g = try grant()
        for inside in ["/repos/acme", "/repos/acme/", "/repos/acme/widgets", "/repos/acme/widgets/issues?state=open", "/repos/acme#top"] {
            XCTAssertTrue(g.matches(target(inside), for: principal, at: now).isAllowed, inside)
        }
        // 此前这些都以 "/repos/acme" 开头，全部放行。
        for outside in ["/repos/acme-evil/widgets", "/repos/acmecorp", "/repos/acme.private/x", "/repos/acm", "/repos", "/"] {
            let decision = g.matches(target(outside), for: principal, at: now)
            XCTAssertFalse(decision.isAllowed, outside)
            XCTAssertEqual(decision.reasonCode, .grantTargetMismatch, outside)
        }
    }

    func testAmbiguousPathsAreRejectedNotGuessed() throws {
        let g = try grant(prefix: "/v1/public")
        // 字符串上以 /v1/public 开头，但对端会解析到别处。
        for sneaky in ["/v1/public/../admin", "/v1/public/./../admin", "/v1/public/..", "/v1/public/%2e%2e/admin",
                       "/v1/public/%2E%2E/admin", "/v1/public%2f..%2fadmin", "/v1/public/..%5cadmin", "/v1/public\\..\\admin",
                       "/v1/public//admin", "/v1/public/a%00b", "/v1/public/%252e%252e/admin", "/v1/public/\u{0}x", "v1/public/x"] {
            let decision = g.matches(target(sneaky), for: principal, at: now)
            XCTAssertFalse(decision.isAllowed, "应拒绝：\(sneaky)")
            XCTAssertEqual(decision.reasonCode, .grantTargetMismatch, sneaky)
        }
        // 名字里带点、带编码的普通字符是正常路径。
        for fine in ["/v1/public/file.tar.gz", "/v1/public/..hidden", "/v1/public/a..b", "/v1/public/caf%C3%A9", "/v1/public/a%20b"] {
            XCTAssertTrue(g.matches(target(fine), for: principal, at: now).isAllowed, fine)
        }
    }

    func testCanonicalPathAndIsWithin() {
        XCTAssertEqual(GrantPathPolicy.canonicalPath("/a/b?x=1#y"), "/a/b")
        XCTAssertEqual(GrantPathPolicy.canonicalPath("/"), "/")
        XCTAssertEqual(GrantPathPolicy.canonicalPath("/a/"), "/a/")
        XCTAssertNil(GrantPathPolicy.canonicalPath(""))
        XCTAssertNil(GrantPathPolicy.canonicalPath("?x"))
        XCTAssertNil(GrantPathPolicy.canonicalPath("/a/../b?ok"))
        XCTAssertTrue(GrantPathPolicy.isWithin(path: "/anything/at/all", prefix: "/"))
        XCTAssertTrue(GrantPathPolicy.isWithin(path: "/a/b", prefix: "/a/"))
        XCTAssertTrue(GrantPathPolicy.isWithin(path: "/a", prefix: "/a/"))
        XCTAssertFalse(GrantPathPolicy.isWithin(path: "/ab", prefix: "/a"))
    }

    func testGrantWithAmbiguousPrefixCannotBeConstructed() {
        for bad in ["v1", "", "/v1/../v2", "/v1//x", "/v1?x=1", "/v1/%2e%2e", "/v1/./x"] {
            XCTAssertThrowsError(try grant(prefix: bad), bad) { error in
                XCTAssertEqual((error as? SandboxFailure)?.reason, .grantInvalid, bad)
            }
        }
        XCTAssertNoThrow(try grant(prefix: "/"))
        XCTAssertNoThrow(try grant(prefix: "/v1/"))
    }

    // MARK: other binding dimensions (此前没有测试)

    func testEveryBindingDimensionIsEnforced() throws {
        let g = try grant(method: "GET")
        XCTAssertEqual(g.matches(target("/repos/acme", method: "POST"), for: principal, at: now).reasonCode, .grantTargetMismatch)
        XCTAssertEqual(g.matches(target("/repos/acme", port: 8443), for: principal, at: now).reasonCode, .grantTargetMismatch)
        XCTAssertEqual(g.matches(target("/repos/acme", host: "evil.example.com"), for: principal, at: now).reasonCode, .grantTargetMismatch)
        XCTAssertEqual(g.matches(NetworkTarget(scheme: "http", host: "api.example.com", port: 443, method: "GET", path: "/repos/acme"),
                                 for: principal, at: now).reasonCode, .grantTargetMismatch)
        let other = Principal(userID: .new(), workspaceID: principal.workspaceID, sandboxID: principal.sandboxID, agentID: principal.agentID)
        XCTAssertEqual(g.matches(target("/repos/acme"), for: other, at: now).reasonCode, .grantSubjectMismatch)
        XCTAssertEqual(g.matches(target("/repos/acme"), for: principal, at: now.addingTimeInterval(61)).reasonCode, .grantExpired)
        XCTAssertEqual(g.matches(target("/repos/acme"), for: principal, at: now.addingTimeInterval(-10)).reasonCode, .grantNotYetValid)
        XCTAssertFalse(g.matches(target("/repos/acme"), for: principal, at: now.addingTimeInterval(-10)).isAllowed)
        // 端口缺省值：grant 不写端口 = scheme 的缺省端口；target 不写端口同理。
        let noPort = try grant(port: nil)
        XCTAssertTrue(noPort.matches(target("/repos/acme", port: 443), for: principal, at: now).isAllowed)
        XCTAssertTrue(noPort.matches(target("/repos/acme", port: nil), for: principal, at: now).isAllowed)
        XCTAssertFalse(noPort.matches(target("/repos/acme", port: 80), for: principal, at: now).isAllowed)
        // method 通配。
        XCTAssertTrue(try grant(method: "*").matches(target("/repos/acme", method: "delete"), for: principal, at: now).isAllowed)
        // host 规范化：大小写与结尾的点。
        XCTAssertTrue(g.matches(target("/repos/acme", host: "API.Example.COM."), for: principal, at: now).isAllowed)
    }

    func testResolverOutcomes() throws {
        let g = try grant()
        XCTAssertEqual(GrantResolver.resolve(grants: [], target: target("/repos/acme"), subject: principal, at: now).decision.reasonCode, .grantNotFound)
        XCTAssertEqual(GrantResolver.resolve(grants: [g], target: target("/repos/acme-evil"), subject: principal, at: now).decision.reasonCode, .grantNotFound)
        let expired = try grant(issuedOffset: -120, expiresOffset: -60)
        XCTAssertEqual(GrantResolver.resolve(grants: [expired], target: target("/repos/acme"), subject: principal, at: now).decision.reasonCode, .grantExpired)
        // 过期的与有效的并存：有效的那条生效。
        let ok = GrantResolver.resolve(grants: [expired, g], target: target("/repos/acme/x"), subject: principal, at: now)
        XCTAssertTrue(ok.decision.isAllowed)
        XCTAssertEqual(ok.grant?.id, g.id)
        // 两条绑定完全相同的 grant 不算歧义。
        let twin = try grant()
        XCTAssertTrue(GrantResolver.resolve(grants: [g, twin], target: target("/repos/acme"), subject: principal, at: now).decision.isAllowed)
    }

    // MARK: decoding

    private func json(_ g: CredentialGrant, mutate: (inout [String: Any]) -> Void) throws -> Data {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(g)) as? [String: Any])
        mutate(&object)
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testDecodingGoesThroughValidation() throws {
        let g = try grant()
        XCTAssertEqual(try JSONDecoder().decode(CredentialGrant.self, from: JSONEncoder().encode(g)), g, "合法的 grant 往返不变")
        // 此前这些都能解码成功——合成的 Decodable 不经过校验。
        let attacks: [(String, (inout [String: Any]) -> Void)] = [
            ("空的 pathPrefix（匹配一切路径）", { $0["pathPrefix"] = "" }),
            ("带点段的 pathPrefix", { $0["pathPrefix"] = "/v1/../" }),
            ("空的 host", { $0["host"] = "" }),
            ("host 里有非法字符", { $0["host"] = "api.example.com/evil" }),
            ("过期时间早于签发时间", { $0["expiresAt"] = ($0["issuedAt"] as! Double) - 1 }),
        ]
        for (name, mutate) in attacks {
            XCTAssertThrowsError(try JSONDecoder().decode(CredentialGrant.self, from: try json(g, mutate: mutate)), name)
        }
        // 解码同样做规范化。
        let shouty = try JSONDecoder().decode(CredentialGrant.self, from: try json(g) { $0["host"] = "API.Example.COM."; $0["scheme"] = "HTTPS"; $0["method"] = "get" })
        XCTAssertEqual(shouty.host, "api.example.com")
        XCTAssertEqual(shouty.scheme, "https")
        XCTAssertEqual(shouty.method, "GET")
        XCTAssertTrue(shouty.matches(target("/repos/acme/x"), for: principal, at: now).isAllowed)
    }

    func testDecodedNetworkTargetIsNormalized() throws {
        let raw = #"{"scheme":"HTTPS","host":"API.Example.COM.","port":443,"method":"get","path":""}"#
        let t = try JSONDecoder().decode(NetworkTarget.self, from: Data(raw.utf8))
        XCTAssertEqual(t, NetworkTarget(scheme: "https", host: "api.example.com", port: 443, method: "GET", path: "/"))
        XCTAssertEqual(try JSONDecoder().decode(NetworkTarget.self, from: JSONEncoder().encode(t)), t)
    }
}
