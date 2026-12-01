import XCTest
import Darwin
@testable import DeskBoxVZ

/// M72：broker 的跳转、凭据与状态隔离。用一个进程内的真实 HTTP 服务（环回），走真实的 URLSession。
final class BrokerRedirectTests: XCTestCase {
    private var server: LoopbackHTTPServer!

    override func setUp() {
        super.setUp()
        server = LoopbackHTTPServer()
    }

    override func tearDown() {
        server.stop()
        super.tearDown()
    }

    /// 环回地址本来会被策略拒绝（M19）；测试里把解析结果替换掉，只留 allowlist / scheme 的判定。
    private func broker(hosts: [String] = ["127.0.0.1"], cap: UInt64 = 65_536, tokens: [String: String] = [:],
                        resolver: @escaping @Sendable (String) -> [String] = { _ in [] },
                        credentialSchemes: Set<String> = ["http"]) -> BrokerService {
        // 本地测试服务监听在随机端口上：把它放进允许的端口（缺省只允许 80 / 443）。
        BrokerService(policy: BrokerPolicy(allowedHosts: hosts, allowedSchemes: ["http"], maxResponseBytes: cap, allowedPorts: [Int(server.port)]),
                      credentials: CredentialBroker(tokenByHost: tokens), resolver: resolver, credentialSchemes: credentialSchemes)
    }
    private func url(_ path: String, host: String = "127.0.0.1") -> URL { URL(string: "http://\(host):\(server.port)\(path)")! }

    func testPlainFetchStillWorks() async throws {
        server.route("/ok") { _ in .init(status: 200, body: "hello") }
        let (data, report) = try await broker().fetch(url("/ok"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello")
        XCTAssertEqual(report.statusCode, 200)
        XCTAssertFalse(report.truncated)
    }

    func testRedirectToHostOutsideAllowlistIsNotFollowed() async throws {
        let port = server.port
        server.route("/go") { _ in .init(status: 302, headers: ["Location": "http://localhost:\(port)/secret"]) }
        server.route("/secret") { _ in .init(status: 200, body: "internal-secret") }
        do {
            let (data, _) = try await broker().fetch(url("/go"))
            XCTFail("跟随了跳转，拿到了：\(String(decoding: data, as: UTF8.self))")
        } catch let error as BrokerError {
            guard case .redirectDenied(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("localhost"), reason)
            XCTAssertFalse(reason.contains("/secret"), "报错里不带跳转目标的路径：\(reason)")
        }
        XCTAssertEqual(server.requestedPaths, ["/go"], "allowlist 之外的目标一个字节都不该被请求")
    }

    func testRedirectWithinAllowlistIsFollowedAndReevaluated() async throws {
        server.route("/a") { _ in .init(status: 301, headers: ["Location": "/b"]) }           // 相对地址
        server.route("/b") { _ in .init(status: 307, headers: ["Location": "/c?x=1"]) }
        server.route("/c") { _ in .init(status: 200, body: "landed") }
        let (data, report) = try await broker().fetch(url("/a"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "landed")
        XCTAssertEqual(report.url.path, "/c")
        XCTAssertEqual(server.requestedPaths, ["/a", "/b", "/c?x=1"])
    }

    func testRedirectToAllowlistedHostThatResolvesToPrivateAddressIsDenied() async throws {
        let port = server.port
        server.route("/go") { _ in .init(status: 302, headers: ["Location": "http://localhost:\(port)/secret"]) }
        server.route("/secret") { _ in .init(status: 200, body: "internal-secret") }
        // localhost 在 allowlist 里，但它解析到内网地址：跳转这一跳同样要过 DNS rebinding 的检查。
        let b = broker(hosts: ["127.0.0.1", "localhost"], resolver: { $0 == "localhost" ? ["10.0.0.5"] : [] })
        do {
            _ = try await b.fetch(url("/go"))
            XCTFail("跟随了跳转")
        } catch let error as BrokerError {
            guard case .redirectDenied(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("10.0.0.5"), reason)
        }
        XCTAssertEqual(server.requestedPaths, ["/go"])
    }

    func testCredentialsAreChosenPerHopAndNeverCarriedOver() async throws {
        let port = server.port
        server.route("/go") { _ in .init(status: 302, headers: ["Location": "http://localhost:\(port)/next"]) }
        server.route("/next") { _ in .init(status: 200, body: "ok") }
        // 只有 127.0.0.1 有凭据；localhost 在 allowlist 里但没有凭据。
        let b = broker(hosts: ["127.0.0.1", "localhost"], tokens: ["127.0.0.1": "Bearer TOP-SECRET"])
        _ = try await b.fetch(url("/go"))
        XCTAssertEqual(server.header("authorization", forPath: "/go"), "Bearer TOP-SECRET", "第一跳带自己主机的凭据")
        XCTAssertNil(server.header("authorization", forPath: "/next"), "凭据被带到了另一个主机")
        // 反过来：第二跳的主机有自己的凭据时，用的是它自己的。
        server.reset()
        let c = broker(hosts: ["127.0.0.1", "localhost"], tokens: ["127.0.0.1": "Bearer A", "localhost": "Bearer B"])
        _ = try await c.fetch(url("/go"))
        XCTAssertEqual(server.header("authorization", forPath: "/go"), "Bearer A")
        XCTAssertEqual(server.header("authorization", forPath: "/next"), "Bearer B")
    }

    /// M73：缺省只在 https 上注入凭据——策略放行了明文 http 时，凭据也不会在明文连接上发出去。
    func testCredentialsAreNotSentOverPlaintextByDefault() async throws {
        server.route("/ok") { _ in .init(status: 200, body: "hello") }
        let b = BrokerService(policy: BrokerPolicy(allowedHosts: ["127.0.0.1"], allowedSchemes: ["http"], allowedPorts: [Int(server.port)]),
                              credentials: CredentialBroker(tokenByHost: ["127.0.0.1": "Bearer TOP-SECRET"]), resolver: { _ in [] })
        let (data, _) = try await b.fetch(url("/ok"))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello", "请求本身照常放行")
        XCTAssertNil(server.header("authorization", forPath: "/ok"), "凭据在明文 HTTP 上发出去了")
    }

    func testRedirectLoopAndBadLocationsFailClosed() async throws {
        server.route("/loop") { _ in .init(status: 302, headers: ["Location": "/loop"]) }
        server.route("/nowhere") { _ in .init(status: 302) }
        server.route("/ftp") { _ in .init(status: 302, headers: ["Location": "ftp://127.0.0.1/x"]) }
        await assertThrows(broker(), url("/loop")) { if case .redirectInvalid = $0 { return true }; return false }
        XCTAssertEqual(server.requestedPaths.count, BrokerService.maxRedirects + 1, "最多跟随 \(BrokerService.maxRedirects) 次")
        await assertThrows(broker(), url("/nowhere")) { if case .redirectInvalid = $0 { return true }; return false }
        await assertThrows(broker(), url("/ftp")) { if case .redirectDenied = $0 { return true }; return false }
        server.route("/missing") { _ in .init(status: 404, body: "no") }
        await assertThrows(broker(), url("/missing")) { $0 == .badStatus(404) }
        await assertThrows(broker(), url("/x", host: "localhost")) { if case .policyDenied = $0 { return true }; return false }
    }

    /// M77：跳转到同一个主机的另一个端口——端口不在允许之列就不跟随。
    func testRedirectToAnotherPortOfAnAllowlistedHostIsDenied() async throws {
        let other = LoopbackHTTPServer()
        defer { other.stop() }
        other.route("/admin") { _ in .init(status: 200, body: "admin-panel") }
        let otherPort = other.port
        server.route("/go") { _ in .init(status: 302, headers: ["Location": "http://127.0.0.1:\(otherPort)/admin"]) }
        do {
            let (data, _) = try await broker().fetch(url("/go"))
            XCTFail("跟随了跳转，拿到了：\(String(decoding: data, as: UTF8.self))")
        } catch let error as BrokerError {
            guard case .redirectDenied(let reason) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(reason.contains("端口不允许"), reason)
        }
        XCTAssertEqual(other.requestedPaths, [], "另一个端口上的服务一个请求都不该收到")
        // 直接请求那个端口同样被拒绝。
        await assertThrows(broker(), URL(string: "http://127.0.0.1:\(otherPort)/admin")!) { if case .policyDenied = $0 { return true }; return false }
    }

    func testOversizedResponseIsCutOffAtTheCap() async throws {
        let big = String(repeating: "x", count: 300_000)
        server.route("/big") { _ in .init(status: 200, body: big) }
        let (data, report) = try await broker(cap: 1024).fetch(url("/big"))
        XCTAssertEqual(data.count, 1024)
        XCTAssertTrue(report.truncated)
        let (exact, exactReport) = try await broker(cap: 300_000).fetch(url("/big"))
        XCTAssertEqual(exact.count, 300_000)
        XCTAssertFalse(exactReport.truncated, "正好等于上限不算截断")
    }

    func testNoCookiesSurviveBetweenRequests() async throws {
        server.route("/login") { _ in .init(status: 200, headers: ["Set-Cookie": "sid=abc123; Path=/"], body: "in") }
        server.route("/ok") { _ in .init(status: 200, body: "hello") }
        let b = broker()
        _ = try await b.fetch(url("/login"))
        _ = try await b.fetch(url("/ok"))
        XCTAssertNil(server.header("cookie", forPath: "/ok"), "上一个请求留下的 cookie 被带进了下一个请求")
        // 另一个 broker 实例（另一台沙箱）同样看不到。
        _ = try await broker().fetch(url("/ok"))
        XCTAssertNil(server.header("cookie", forPath: "/ok"))
    }

    private func assertThrows(_ broker: BrokerService, _ url: URL, _ match: (BrokerError) -> Bool,
                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await broker.fetch(url)
            XCTFail("期望失败：\(url)", file: file, line: line)
        } catch let error as BrokerError {
            XCTAssertTrue(match(error), "\(url) → \(error)", file: file, line: line)
        } catch {
            XCTFail("\(url) → \(error)", file: file, line: line)
        }
    }
}

/// 只够测试用的 HTTP/1.1 服务：环回、每个连接一个请求、`Connection: close`。
final class LoopbackHTTPServer: @unchecked Sendable {
    struct Response {
        var status: Int
        var headers: [String: String] = [:]
        var body: String = ""
    }
    struct Request { let target: String; let headers: [String: String] }

    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var routes: [String: (Request) -> Response] = [:]
    private var requests: [Request] = []
    private var stopped = false

    init() {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        fd = sock
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        precondition(bound == 0, "bind errno=\(errno)")
        listen(sock, 32)
        var actual = sockaddr_in(); var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &length) } }
        port = UInt16(bigEndian: actual.sin_port)
        Thread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { break }
                Thread { [self] in handle(client) }.start()
            }
        }.start()
    }

    func route(_ path: String, _ handler: @escaping (Request) -> Response) { lock.lock(); routes[path] = handler; lock.unlock() }
    func reset() { lock.lock(); requests = []; lock.unlock() }
    var requestedPaths: [String] { lock.lock(); defer { lock.unlock() }; return requests.map(\.target) }
    func header(_ name: String, forPath path: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return requests.last { $0.target.split(separator: "?")[0] == path }?.headers[name.lowercased()]
    }
    func stop() {
        lock.lock(); let done = stopped; stopped = true; lock.unlock()
        if !done { shutdown(fd, SHUT_RDWR); close(fd) }
    }

    private func handle(_ client: Int32) {
        defer { close(client) }
        var raw = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while raw.range(of: Data("\r\n\r\n".utf8)) == nil {
            let n = read(client, &buffer, buffer.count)
            if n <= 0 { return }
            raw.append(buffer, count: n)
        }
        let lines = String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count >= 2 else { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let request = Request(target: String(parts[1]), headers: headers)
        lock.lock()
        requests.append(request)
        let handler = routes[String(parts[1].split(separator: "?")[0])]
        lock.unlock()
        let response = handler?(request) ?? Response(status: 404, body: "not found")
        let body = Data(response.body.utf8)
        var head = "HTTP/1.1 \(response.status) X\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
        for (key, value) in response.headers { head += "\(key): \(value)\r\n" }
        head += "\r\n"
        var out = Data(head.utf8); out.append(body)
        out.withUnsafeBytes { pointer in
            var sent = 0
            while sent < out.count {
                let n = write(client, pointer.baseAddress! + sent, out.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
