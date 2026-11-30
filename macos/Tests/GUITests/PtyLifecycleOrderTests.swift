import XCTest
@testable import DeskBoxGUI

/// M56 / M60：关掉终端马上再开——daemon 必须先收到「关闭」再收到「打开」。
/// （顺序反了的话，「打开」会被以「这台沙箱已有终端会话」拒绝。）
final class PtyLifecycleOrderTests: XCTestCase {
    func testCloseReachesTheDaemonBeforeTheNextOpen() {
        let dir = "/tmp/dbxg-\(UUID().uuidString.prefix(8))"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/d.sock"
        let daemon = FakeDaemon(path: path, reply: #"{"ok":true,"ptySessionId":"S"}"#)
        defer { daemon.stop() }
        let client = DaemonSocketClient(sockPath: path)

        func lifecycleKinds() -> [String] {
            daemon.requests.compactMap { raw in
                ["ptyOpen", "ptyClose"].first { raw.contains("\"kind\":\"\($0)\"") }
            }
        }

        let rounds = 25
        var previous = PtySessionModel(sandboxId: "A", client: client)
        previous.open()
        spinMainRunLoop(until: { previous.running }, timeout: 5)
        XCTAssertTrue(previous.running, "第一个终端没有打开")
        for round in 1...rounds {
            let next = PtySessionModel(sandboxId: "A", client: client)
            previous.close()
            next.open()           // 紧跟着，不等
            spinMainRunLoop(until: { next.running }, timeout: 5)
            XCTAssertTrue(next.running, "第 \(round) 轮：终端没有打开")
            previous = next
        }
        previous.close()
        spinMainRunLoop(until: { lifecycleKinds().count >= 2 * rounds + 2 }, timeout: 5)

        let kinds = lifecycleKinds()
        XCTAssertEqual(kinds.count, 2 * rounds + 2, "\(kinds)")
        // 严格交替：open, close, open, close, …
        let inversions = kinds.enumerated().filter { index, kind in kind != (index % 2 == 0 ? "ptyOpen" : "ptyClose") }
        XCTAssertTrue(inversions.isEmpty, "有 \(inversions.count) 处顺序不对（第一处在第 \(inversions.first?.offset ?? -1) 个请求）：\(kinds)")
    }
}
