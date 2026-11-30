import Combine
import XCTest
@testable import DeskBoxGUI

/// M57：LogStore 可以从任何线程 append，但变更通知只能在主线程上发出。
/// （在后台线程上发出时，SwiftUI 会在那个线程更新视图并同步等主线程——与主线程互相等，App 卡死。）
final class LogStoreThreadingTests: XCTestCase {
    func testChangeNotificationsAreAlwaysDeliveredOnTheMainThread() {
        let store = LogStore()
        let offMain = Box(0), total = Box(0)
        let sink = store.objectWillChange.sink {
            total.value += 1
            if !Thread.isMainThread { offMain.value += 1 }
        }
        defer { sink.cancel() }
        let done = expectation(description: "appended")
        DispatchQueue.global().async {
            for i in 0..<50 { store.append("line \(i)") }
            DispatchQueue.main.async { done.fulfill() }
        }
        wait(for: [done], timeout: 5)
        // 让排在主队列上的通知都跑完。
        let drained = expectation(description: "drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 5)
        XCTAssertEqual(store.lines.count, 50)
        XCTAssertEqual(offMain.value, 0, "有 \(offMain.value) 次变更通知是在后台线程上发出的")
        XCTAssertGreaterThan(total.value, 0, "界面必须能收到变更通知")
    }

    func testAppendSplitsLinesAndCapsHistory() {
        let store = LogStore()
        store.append("a\nb\n\nc")
        XCTAssertEqual(store.lines, ["a", "b", "c"])
        for i in 0..<600 { store.append("x\(i)") }
        XCTAssertEqual(store.lines.count, 500)
        XCTAssertEqual(store.lines.last, "x599")
    }
}

private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock(); private var stored: T
    init(_ value: T) { stored = value }
    var value: T { get { lock.lock(); defer { lock.unlock() }; return stored } set { lock.lock(); stored = newValue; lock.unlock() } }
}
