import XCTest
@testable import DeskBoxGUI

/// M53：不可撤销的操作先确认。
final class ActionConfirmationTests: XCTestCase {
    func testWhichActionsAsk() {
        for action in SandboxAction.allCases {
            let prompt = ActionConfirmation.prompt(for: action, sandboxId: "ABCDEFGH-1234", state: "running")
            switch action {
            case .rm, .restart, .stop:
                XCTAssertNotNil(prompt, action.rawValue)
                XCTAssertEqual(prompt?.target, .sandbox(action: action, sandboxId: "ABCDEFGH-1234"))
                XCTAssertTrue(prompt!.title.contains("ABCDEFGH"), prompt!.title)
                XCTAssertFalse(["OK", "确定", "是"].contains(prompt!.confirmLabel), "确认按钮要说出做什么")
            case .terminal, .console, .exec, .suspend, .resume:
                XCTAssertNil(prompt, "\(action.rawValue) 可以撤销 / 没有损失，不该打断")
            }
        }
    }

    func testMessagesSayWhatIsLost() {
        let rm = ActionConfirmation.prompt(for: .rm, sandboxId: "A", state: "running")!
        XCTAssertTrue(rm.message.contains("/workspace") && rm.message.contains("不能撤销"), rm.message)
        let rmFailed = ActionConfirmation.prompt(for: .rm, sandboxId: "A", state: "failed")!
        XCTAssertFalse(rmFailed.message.contains("立刻结束"), "failed 的沙箱已经不在运行：\(rmFailed.message)")
        XCTAssertTrue(rmFailed.message.contains("不能撤销"))
        let restart = ActionConfirmation.prompt(for: .restart, sandboxId: "A", state: "running")!
        XCTAssertTrue(restart.message.contains("数据不保留") && restart.message.contains("新的 sandbox id"), restart.message)
        let stop = ActionConfirmation.prompt(for: .stop, sandboxId: "A", state: "running")!
        XCTAssertTrue(stop.message.contains("Suspend"), "给出不丢现场的替代做法：\(stop.message)")
        // 每个提示的 id 不同（SwiftUI 用它区分对话框）。
        XCTAssertEqual(Set([rm.id, restart.id, stop.id]).count, 3)
    }

    func testShutdownAsksOnlyWhenThereAreSandboxes() {
        XCTAssertNil(ActionConfirmation.shutdownPrompt(sandboxCount: 0))
        let prompt = ActionConfirmation.shutdownPrompt(sandboxCount: 3)
        XCTAssertEqual(prompt?.target, .shutdownDaemon)
        XCTAssertTrue(prompt!.message.contains("3 台"), prompt!.message)
    }

    func testViewModelOnlyRegistersUntilConfirmed() {
        // socket 不存在：如果 request() 真的发了请求，errorText / execOutput 会被写入。
        let model = SandboxViewModel(client: DaemonSocketClient(sockPath: "/nonexistent/dbx.sock"))
        XCTAssertFalse(model.request(.rm, sandboxId: "A", daemonManager: nil))
        XCTAssertEqual(model.pendingConfirmation?.target, .sandbox(action: .rm, sandboxId: "A"))
        // 再点另一个：以最后一次为准（同时只有一个对话框）。
        XCTAssertFalse(model.request(.stop, sandboxId: "B", daemonManager: nil))
        XCTAssertEqual(model.pendingConfirmation?.target, .sandbox(action: .stop, sandboxId: "B"))
        model.cancelPending()
        XCTAssertNil(model.pendingConfirmation)
        // 没有登记时确认是空操作。
        model.confirmPending(daemonManager: nil)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.execOutput, "", "确认之前不应该发出任何请求")
        // 纯界面动作：不登记也不提交。
        XCTAssertFalse(model.request(.console, sandboxId: "A", daemonManager: nil))
        XCTAssertNil(model.pendingConfirmation)
    }

    func testConfirmSubmitsExactlyTheRegisteredAction() {
        let model = SandboxViewModel(client: DaemonSocketClient(sockPath: "/nonexistent/dbx.sock"))
        model.request(.rm, sandboxId: "A", daemonManager: nil)
        let done = expectation(description: "submitted")
        model.confirmPending(now: Date().addingTimeInterval(1), daemonManager: nil) { result in
            // 连不上：说明请求确实发了出去。
            if case .failure = result { done.fulfill() }
        }
        XCTAssertNil(model.pendingConfirmation, "确认之后立刻清掉，不会被执行两次")
        wait(for: [done], timeout: 10)
    }

    // MARK: M78 ConfirmationGate

    func testGateVerdicts() {
        let shown = Date(timeIntervalSince1970: 1_000)
        func verdict(pending: String? = "rm:A", expected: String? = "rm:A", after: TimeInterval = 1, quitting: Bool = false) -> ConfirmationGate.Verdict {
            ConfirmationGate.verdict(pendingID: pending, expectedID: expected, shownAt: shown, now: shown.addingTimeInterval(after), quitting: quitting)
        }
        XCTAssertEqual(verdict(), .execute)
        XCTAssertEqual(verdict(expected: nil), .execute, "不带标识的调用（测试 / 旧调用点）按当前的算")
        // 对话框出现后不到 0.4 秒：不算数，并取消。
        XCTAssertEqual(verdict(after: 0.0), .cancel)
        XCTAssertEqual(verdict(after: 0.39), .cancel)
        XCTAssertEqual(verdict(after: 0.41), .execute)
        // 别的对话框的回调：什么都不动。
        XCTAssertEqual(verdict(expected: "stop:B"), .ignore)
        XCTAssertEqual(verdict(expected: "stop:B", after: 0.0), .ignore, "不相干的回调连「取消」都不触发")
        XCTAssertEqual(verdict(pending: nil), .ignore)
        // 正在退出：取消。
        XCTAssertEqual(verdict(quitting: true), .cancel)
        XCTAssertEqual(ConfirmationGate.verdict(pendingID: "rm:A", expectedID: "rm:A", shownAt: nil, now: shown, quitting: false), .cancel,
                       "不知道什么时候出现的：不执行")
    }

    func testTooFastConfirmationSubmitsNothingAndCancels() {
        let model = SandboxViewModel(client: DaemonSocketClient(sockPath: "/nonexistent/dbx.sock"))
        model.request(.rm, sandboxId: "A", daemonManager: nil)
        let id = model.pendingConfirmation!.id
        model.confirmPending(expecting: id, daemonManager: nil)        // 立刻「确认」
        XCTAssertNil(model.pendingConfirmation, "被取消")
        XCTAssertEqual(model.submittedKinds, [], "什么都没有提交")
    }

    func testCallbacksFromAnotherDialogDoNotTouchTheCurrentOne() {
        let model = SandboxViewModel(client: DaemonSocketClient(sockPath: "/nonexistent/dbx.sock"))
        model.request(.stop, sandboxId: "A", daemonManager: nil)
        let first = model.pendingConfirmation!.id
        model.cancelPending(expecting: first)
        model.request(.rm, sandboxId: "B", daemonManager: nil)
        let second = model.pendingConfirmation!.id
        XCTAssertNotEqual(first, second)
        // 上一个对话框晚到的「确认」与「取消」。
        model.confirmPending(expecting: first, now: Date().addingTimeInterval(5), daemonManager: nil)
        XCTAssertEqual(model.pendingConfirmation?.id, second, "晚到的确认不执行、也不取消当前的")
        XCTAssertEqual(model.submittedKinds, [])
        model.cancelPending(expecting: first)
        XCTAssertEqual(model.pendingConfirmation?.id, second, "晚到的取消不取消当前的")
        // 当前这一个：等够了再确认，才执行。
        model.confirmPending(expecting: second, now: Date().addingTimeInterval(5), daemonManager: nil)
        XCTAssertNil(model.pendingConfirmation)
        XCTAssertEqual(model.submittedKinds, ["rm"])
    }

    func testShownAtRestartsOnlyWhenThePromptChanges() {
        let model = SandboxViewModel(client: DaemonSocketClient(sockPath: "/nonexistent/dbx.sock"))
        XCTAssertNil(model.pendingShownAt)
        model.request(.rm, sandboxId: "A", daemonManager: nil)
        let firstShown = model.pendingShownAt
        XCTAssertNotNil(firstShown)
        model.request(.rm, sandboxId: "A", daemonManager: nil)      // 同一个提示再登记一次
        XCTAssertEqual(model.pendingShownAt, firstShown, "同一个提示不重新计时")
        model.request(.stop, sandboxId: "A", daemonManager: nil)
        XCTAssertNotEqual(model.pendingShownAt, firstShown, "换了提示：重新计时")
        model.cancelPending()
        XCTAssertNil(model.pendingShownAt)
    }
}
