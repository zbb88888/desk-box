import XCTest
@testable import DeskBoxCore

/// M51：版本偏差。
final class VersionSkewTests: XCTestCase {
    func testDaemonSkew() {
        XCTAssertEqual(BuildRevision.skew(daemonRevision: 51, clientRevision: 51), .same)
        XCTAssertEqual(BuildRevision.skew(daemonRevision: 46, clientRevision: 51), .daemonOlder(daemonRevision: 46))
        XCTAssertEqual(BuildRevision.skew(daemonRevision: nil, clientRevision: 51), .daemonOlder(daemonRevision: nil))
        XCTAssertEqual(BuildRevision.skew(daemonRevision: 60, clientRevision: 51), .daemonNewer(daemonRevision: 60))
        XCTAssertEqual(BuildRevision.skew(daemonRevision: BuildRevision.current), .same)
    }

    func testNotes() {
        XCTAssertNil(BuildRevision.note(for: .same))
        let unknown = BuildRevision.note(for: .daemonOlder(daemonRevision: nil))
        XCTAssertNotNil(unknown)
        XCTAssertTrue(unknown!.contains("不认识版本查询"), unknown!)
        XCTAssertTrue(unknown!.contains("重启 daemon"), unknown!)
        XCTAssertTrue(unknown!.contains("所有沙箱"), "重启的代价必须说清楚：\(unknown!)")
        XCTAssertTrue(BuildRevision.note(for: .daemonOlder(daemonRevision: 46))!.contains("修订 46"))
        XCTAssertTrue(BuildRevision.note(for: .daemonNewer(daemonRevision: 99))!.contains("更新客户端"))
    }

    func testMissingFixesDependOnHowOldTheDaemonIs() {
        let all = BuildRevision.notableDaemonFixes.map(\.summary)
        XCTAssertEqual(BuildRevision.missingFixes(daemonRevision: nil), all, "不知道多旧：全部列出")
        XCTAssertEqual(BuildRevision.missingFixes(daemonRevision: BuildRevision.current), [])
        let since45 = BuildRevision.missingFixes(daemonRevision: 45)
        XCTAssertTrue(since45.contains { $0.contains("崩溃") })
        XCTAssertFalse(since45.contains { $0.contains("终端关闭后无法再次打开") })
        // 列表按修订号递增，且没有哪一条指向未来的修订。
        let revisions = BuildRevision.notableDaemonFixes.map(\.revision)
        XCTAssertEqual(revisions, revisions.sorted())
        XCTAssertLessThanOrEqual(revisions.max() ?? 0, BuildRevision.current)
    }

    func testHeadlineFixesPutSevereOnesFirst() {
        let all = BuildRevision.headlineFixes(daemonRevision: nil)
        XCTAssertEqual(all.count, 3)
        XCTAssertTrue(all.contains { $0.contains("崩溃") }, "不知道多旧时必须点名崩溃那一条：\(all)")
        // 不写死具体是哪一条（M72 加了一条新的严重修复，写死的断言就失败了——而 CI 当时没能发现，见 M73）。
        let severe = BuildRevision.notableDaemonFixes.filter(\.severe)
        XCTAssertEqual(all[0], severe.last?.summary, "严重的里面新的在前：\(all)")
        XCTAssertEqual(all, Array(severe.suffix(3).reversed().map(\.summary)), "严重的够 3 条时只列严重的")
        // 严重的排在前面；它们之后是不严重的，新的在前。
        let afterM55 = BuildRevision.notableDaemonFixes.filter { $0.revision > 55 }
        let expected = afterM55.filter(\.severe).reversed().map(\.summary) + afterM55.filter { !$0.severe }.reversed().map(\.summary)
        XCTAssertEqual(BuildRevision.headlineFixes(daemonRevision: 55), Array(expected.prefix(3)))
        // 只缺不严重的：照常列出，新的在前。
        let onlyMinor = BuildRevision.notableDaemonFixes.last { !$0.severe }!
        if !BuildRevision.notableDaemonFixes.contains(where: { $0.severe && $0.revision >= onlyMinor.revision }) {
            XCTAssertEqual(BuildRevision.headlineFixes(daemonRevision: onlyMinor.revision - 1).first, onlyMinor.summary)
        }
        XCTAssertEqual(BuildRevision.headlineFixes(daemonRevision: BuildRevision.current), [])
        XCTAssertEqual(BuildRevision.headlineFixes(daemonRevision: nil, limit: 1).count, 1)
    }

    func testUnknownInfoRejectionIsRecognisedFromTheOldDaemonsWording() {
        XCTAssertTrue(BuildRevision.isUnknownInfoRejection("request rejected (kind=info): unknown kind=info"))
        XCTAssertFalse(BuildRevision.isUnknownInfoRejection("request rejected (kind=exec): unknown kind=execCancel"))
        XCTAssertFalse(BuildRevision.isUnknownInfoRejection("cannot connect to daemon"))
    }

    // MARK: guest

    private func stats(_ json: String) throws -> SandboxStats {
        try JSONDecoder().decode(SandboxStats.self, from: Data(json.utf8))
    }

    func testOldGuestReportsEverythingMissing() throws {
        let findings = GuestCapabilityReport.findings(for: try stats(#"{"activeExecGroups":0}"#))
        XCTAssertEqual(findings.map(\.id), ["child-fds", "broker-control-plane", "workspace-receiver", "exec-output", "broker-result", "broker-partial", "exec-cancel"])
        XCTAssertEqual(findings.filter { $0.severity == .isolation }.count, 3)
        XCTAssertTrue(GuestCapabilityReport.needsAttention(findings))
        XCTAssertTrue(findings.allSatisfy { $0.summary.contains("（M") }, "每条都指向引入修复的里程碑")
    }

    func testCurrentGuestHasNoFindings() throws {
        let current = try stats(#"{"activeExecGroups":0,"workspaceSyncVersion":2,"execOutputVersion":2,"execCancelVersion":1,"brokerVersion":4,"childFdsVersion":1}"#)
        XCTAssertEqual(GuestCapabilityReport.findings(for: current), [])
        XCTAssertFalse(GuestCapabilityReport.needsAttention([]))
    }

    func testIntermediateGuests() throws {
        // M42 的 guest（broker 2，没有 childFds）：控制面经 broker 杀不掉了，但 stdin 仍是控制通道。
        let m42 = try stats(#"{"workspaceSyncVersion":2,"execOutputVersion":2,"execCancelVersion":1,"brokerVersion":2}"#)
        XCTAssertEqual(GuestCapabilityReport.findings(for: m42).map(\.id), ["child-fds", "broker-result", "broker-partial"])
        // 只缺取消：是功能缺失，不算「需要尽快处理」。
        let noCancel = try stats(#"{"workspaceSyncVersion":2,"execOutputVersion":2,"brokerVersion":4,"childFdsVersion":1}"#)
        let findings = GuestCapabilityReport.findings(for: noCancel)
        XCTAssertEqual(findings.map(\.id), ["exec-cancel"])
        XCTAssertFalse(GuestCapabilityReport.needsAttention(findings))
    }

    func testCapabilitiesOverloadAgreesWithStats() throws {
        XCTAssertEqual(GuestCapabilityReport.findings(for: GuestCapabilities()).count, 7)
        XCTAssertEqual(GuestCapabilityReport.findings(for: GuestCapabilities(workspaceSyncVersion: 2, execOutputVersion: 2, execCancelVersion: 1, brokerVersion: 4, childFdsVersion: 1)), [])
        let s = try stats(#"{"workspaceSyncVersion":2,"brokerVersion":2}"#)
        XCTAssertEqual(GuestCapabilityReport.findings(for: s),
                       GuestCapabilityReport.findings(for: GuestCapabilities(workspaceSyncVersion: 2, brokerVersion: 2)))
    }

    /// M68：broker 3 的 guest（M43–M67 的正式构建）只缺「失败的下载留下空文件」这一项。
    func testBrokerThreeGuestLacksOnlyThePartialDownloadFix() throws {
        let m67 = try stats(#"{"workspaceSyncVersion":2,"execOutputVersion":2,"execCancelVersion":1,"brokerVersion":3,"childFdsVersion":1}"#)
        let findings = GuestCapabilityReport.findings(for: m67)
        XCTAssertEqual(findings.map(\.id), ["broker-partial"])
        XCTAssertEqual(findings.first?.severity, .reliability)
        XCTAssertTrue(findings.first?.summary.contains("清空") ?? false)
        XCTAssertTrue(GuestCapabilityReport.needsAttention(findings))
    }

    func testFaultFixtureIsCalledOut() throws {
        let fixture = try stats(#"{"workspaceSyncVersion":2,"execOutputVersion":2,"execCancelVersion":1,"brokerVersion":4,"childFdsVersion":1,"testFaults":true}"#)
        let findings = GuestCapabilityReport.findings(for: fixture)
        XCTAssertEqual(findings.map(\.id), ["test-faults"])
        XCTAssertTrue(GuestCapabilityReport.needsAttention(findings))
    }
}
