import XCTest
@testable import DeskBoxCore

/// M75：由 guest 的帧驱动增长的宿主状态都有上限。
final class GuestFrameLimitsTests: XCTestCase {
    func testBoundedBufferDropsOldestAndCounts() {
        var buffer = BoundedBuffer<Int>(capacity: 3)
        XCTAssertFalse(buffer.append(1))
        XCTAssertFalse(buffer.append(2))
        XCTAssertFalse(buffer.append(3))
        XCTAssertTrue(buffer.append(4), "满了：这一次丢了东西")
        XCTAssertEqual(buffer.elements, [2, 3, 4])
        XCTAssertEqual(buffer.droppedCount, 1)
        for value in 5...1000 { buffer.append(value) }
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.elements, [998, 999, 1000])
        XCTAssertEqual(buffer.droppedCount, 997)
        buffer.removeAll { $0 == 999 }
        XCTAssertEqual(buffer.elements, [998, 1000])
        XCTAssertEqual(buffer.remove(at: 0), 998)
        XCTAssertFalse(buffer.append(7), "有空位了")
    }

    func testEvictionCanProtectSomeElements() {
        // 终端事件：满了只丢「输出」，不丢会话状态（opened / exit）。
        var buffer = BoundedBuffer<String>(capacity: 3)
        buffer.append("opened")
        buffer.append("out-1")
        buffer.append("out-2")
        XCTAssertTrue(buffer.append("out-3", evictable: { $0.hasPrefix("out") }))
        XCTAssertEqual(buffer.elements, ["opened", "out-2", "out-3"], "最旧的输出被丢，opened 留着")
        XCTAssertTrue(buffer.append("exit", evictable: { $0.hasPrefix("out") }))
        XCTAssertEqual(buffer.elements, ["opened", "out-3", "exit"])
        // 没有可丢的：新来的被丢，已有的不动。
        var pinned = BoundedBuffer<String>(capacity: 2)
        pinned.append("opened"); pinned.append("exit")
        XCTAssertTrue(pinned.append("out", evictable: { $0.hasPrefix("out") }))
        XCTAssertEqual(pinned.elements, ["opened", "exit"])
        XCTAssertEqual(pinned.droppedCount, 1)
    }

    func testInFlightLimiter() {
        var limiter = InFlightLimiter(limit: GuestFrameLimits.maxInFlightBrokerFetches)
        for _ in 0..<4 { XCTAssertTrue(limiter.tryAcquire()) }
        XCTAssertFalse(limiter.tryAcquire(), "第 5 个被拒绝")
        XCTAssertFalse(limiter.tryAcquire())
        XCTAssertEqual(limiter.rejectedCount, 2)
        XCTAssertEqual(limiter.inFlight, 4)
        limiter.release()
        XCTAssertTrue(limiter.tryAcquire(), "归还一个之后又能进")
        for _ in 0..<10 { limiter.release() }
        XCTAssertEqual(limiter.inFlight, 0, "多归还不会变成负数")
        XCTAssertTrue(limiter.tryAcquire())
    }

    func testAuditSinkIsBounded() {
        let sink = InMemoryAuditSink(capacity: 100)
        let sandbox = SandboxID.new()
        for _ in 0..<10_000 {
            sink.record(AuditEvent(platform: .vz, sandboxID: sandbox, action: .channelEvent, decision: .allow(), correlationID: UUID()))
        }
        XCTAssertEqual(sink.events.count, 100, "此前是只增不减的数组")
        XCTAssertEqual(sink.droppedCount, 9_900)
        // 缺省上限。
        let standard = InMemoryAuditSink()
        for _ in 0..<(GuestFrameLimits.maxAuditEvents + 50) {
            standard.record(AuditEvent(platform: .vz, sandboxID: sandbox, action: .channelEvent, decision: .allow(), correlationID: UUID()))
        }
        XCTAssertEqual(standard.events.count, GuestFrameLimits.maxAuditEvents)
    }

    func testLimitsAreSane() {
        XCTAssertGreaterThanOrEqual(GuestFrameLimits.maxPendingPtyEvents, 1024, "正常的终端突发不该被丢")
        XCTAssertLessThanOrEqual(GuestFrameLimits.maxPendingPtyEvents * 1100, 16 * 1024 * 1024, "每台沙箱的终端积压不超过 ~16MiB")
        XCTAssertEqual(GuestFrameLimits.maxInFlightBrokerFetches, 4, "与 guest 自己的槽位数一致")
    }
}
