import XCTest
@testable import DeskBoxCore
@testable import DeskBoxVZ

/// M71：覆盖率指出的几处没有测试的核心逻辑里发现的问题。
final class CoreHardeningM71Tests: XCTestCase {
    // MARK: OCI 校验（运行中的路径）

    private func spec(args: [String] = ["/bin/echo", "hi"], env: [String]? = nil, uid: Int = 65_534, gid: Int = 65_534) -> OciRuntimeSpec {
        OciRuntimeSpec(ociVersion: "1.0.2", root: nil,
                       process: OciRuntimeSpec.Process(args: args, cwd: "/workspace", env: env, user: OciRuntimeSpec.User(uid: uid, gid: gid)),
                       mounts: nil, linux: nil)
    }
    private let bundle = URL(fileURLWithPath: "/nonexistent/bundle", isDirectory: true)

    func testOciRejectsNonNobodyGid() {
        XCTAssertNoThrow(try OciPolicyValidator.validate(spec: spec(), bundleDir: bundle))
        for gid in [0, 1, 20, 65_533, -1] {
            XCTAssertThrowsError(try OciPolicyValidator.validate(spec: spec(gid: gid), bundleDir: bundle), "gid=\(gid)") { error in
                XCTAssertEqual(error as? OciPolicyError, .gidNotNobody(gid))
            }
        }
        // uid 的检查仍然先于 gid。
        XCTAssertThrowsError(try OciPolicyValidator.validate(spec: spec(uid: 0, gid: 0), bundleDir: bundle)) { error in
            XCTAssertEqual(error as? OciPolicyError, .uidNotNobody(0))
        }
    }

    func testOciRejectsControlCharactersInArgsAndEnvValues() {
        for (index, args) in [(1, ["/bin/echo", "safe\u{0}--evil"]), (0, ["/bin/sh\u{0}", "-c"]), (2, ["/bin/sh", "-c", "echo a\necho b"]), (1, ["/bin/echo", "\u{1B}[2J"])] {
            XCTAssertThrowsError(try OciPolicyValidator.validate(spec: spec(args: args), bundleDir: bundle), "\(args)") { error in
                XCTAssertEqual(error as? OciPolicyError, .argumentContainsControlCharacter(index))
            }
        }
        for value in ["a\u{0}b", "line1\nline2", "x\ry", "\u{7F}"] {
            XCTAssertThrowsError(try OciPolicyValidator.validate(spec: spec(env: ["GREETING=\(value)"]), bundleDir: bundle)) { error in
                XCTAssertEqual(error as? OciPolicyError, .envValueContainsControlCharacter("GREETING"))
            }
        }
        // 制表符、空格、非 ASCII 文本是正常内容。
        XCTAssertNoThrow(try OciPolicyValidator.validate(spec: spec(args: ["/bin/echo", "a\tb", "你好 world"], env: ["GREETING=héllo\tthere"]), bundleDir: bundle))
        XCTAssertTrue(OciPolicyError.gidNotNobody(0).description.contains("gid=0"))
    }

    // MARK: WorkloadSpecCompiler（尚未被运行路径调用）

    func testExposedPortParsingDoesNotCrashOnEmptyInput() {
        // 此前 "" 与 "/" 会越界崩溃。
        for bad in ["", "/", "//", "/tcp", "0", "65536", "80/sctp", "80/tcp/x", "abc"] {
            let result = WorkloadSpecCompiler.compile(image: OCIImageConfig(exposedPorts: [bad]), policy: CompilerPolicy())
            XCTAssertEqual(result.rejection?.reasonCode, .specPortInvalid, "\"\(bad)\"")
        }
        let ok = WorkloadSpecCompiler.compile(image: OCIImageConfig(exposedPorts: ["8080", "53/udp", "443/TCP"]), policy: CompilerPolicy())
        XCTAssertNil(ok.rejection)
        XCTAssertEqual(ok.spec.declaredPorts.count, 3)
    }

    func testRootGroupIsTreatedLikeRoot() {
        for user in ["1000:0", "65534:0", "1:00"] {
            let result = WorkloadSpecCompiler.compile(image: OCIImageConfig(user: user), policy: CompilerPolicy())
            XCTAssertEqual(result.rejection?.reasonCode, .specUserRootDenied, user)
        }
        let allowed = WorkloadSpecCompiler.compile(image: OCIImageConfig(user: "1000:0"), policy: CompilerPolicy(allowGuestRoot: true))
        XCTAssertNil(allowed.rejection)
        XCTAssertEqual(allowed.spec.gid, 0)
        let normal = WorkloadSpecCompiler.compile(image: OCIImageConfig(user: "1000:1000"), policy: CompilerPolicy())
        XCTAssertNil(normal.rejection)
        XCTAssertEqual(normal.spec.uid, 1000)
        XCTAssertEqual(normal.spec.gid, 1000)
        // 其它没有测试过的 user 形式。
        for root in ["root", "0", "0:0", "0:5", " 0 ", "+0"] {
            XCTAssertEqual(WorkloadSpecCompiler.compile(image: OCIImageConfig(user: root), policy: CompilerPolicy()).rejection?.reasonCode, .specUserRootDenied, root)
        }
        for invalid in ["nobody", "1000:staff", "1:2:3", "-1", "1e3"] {
            XCTAssertEqual(WorkloadSpecCompiler.compile(image: OCIImageConfig(user: invalid), policy: CompilerPolicy()).rejection?.reasonCode, .specUserInvalid, invalid)
        }
        XCTAssertEqual(WorkloadSpecCompiler.compile(image: OCIImageConfig(user: "1234:"), policy: CompilerPolicy()).spec.gid, 65_534, "省略 gid → 非 root 的缺省组")
    }

    // MARK: 凭据域（运行中的路径）

    func testDomainIDIsAsciiOnly() {
        for ok in ["personal", "work-2024_x", "a", "0", String(repeating: "z", count: 32)] {
            XCTAssertTrue(CredentialDomainID(ok).isValid, ok)
        }
        // 此前这些都能通过：Character.isLowercase / isNumber 是 Unicode 语义。
        for lookalike in ["w\u{043E}rk",            // 西里尔字母 о
                          "caf\u{00E9}",            // é
                          "cafe\u{0301}",           // e + 组合重音
                          "\u{FF41}\u{FF42}\u{FF43}", // 全角 abc
                          "x\u{00B2}",              // ²
                          "\u{0663}",               // 阿拉伯数字 ٣
                          "\u{4E00}",               // 一
                          "stra\u{00DF}e"] {        // ß
            XCTAssertFalse(CredentialDomainID(lookalike).isValid, "应拒绝：\(lookalike)")
        }
        for bad in ["", "Work", "a b", "a/b", "a.b", "..", String(repeating: "z", count: 33)] {
            XCTAssertFalse(CredentialDomainID(bad).isValid, bad)
        }
    }

    func testBrokerResolutionValidatesFileNamesEvenOnUnvalidatedRegistries() throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("dbx-m71-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("creds"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        try Data("{}".utf8).write(to: root.appendingPathComponent("outside.json"))
        try Data("{}".utf8).write(to: root.appendingPathComponent("creds/policy.json"))
        let id = CredentialDomainID("work")
        func registry(policy: String?, credentials: String? = nil) -> DomainRegistry {
            // 直接构造，不经过 load / validated()——broker 的调用点就是这样用的。
            DomainRegistry(manifest: CredentialDomainsManifest(defaultDomain: id, domains: [
                CredentialDomain(domainID: id, brokerPolicyFile: policy, brokerCredentialsFile: credentials)]),
                           credentialRoot: root.appendingPathComponent("creds"))
        }
        XCTAssertEqual(try registry(policy: "policy.json").resolveForBroker(id).policyURL?.lastPathComponent, "policy.json")
        for escape in ["../outside.json", "/etc/hosts", "sub/../../outside.json", "a\\b", ""] {
            XCTAssertThrowsError(try registry(policy: escape).resolveForBroker(id), "policy=\(escape)") { error in
                XCTAssertEqual((error as? DomainResolutionError)?.reasonCode, "domain-path-escape", escape)
            }
            XCTAssertThrowsError(try registry(policy: "policy.json", credentials: escape).resolveForBroker(id), "credentials=\(escape)") { error in
                XCTAssertEqual((error as? DomainResolutionError)?.reasonCode, "domain-path-escape", escape)
            }
        }
    }
}
