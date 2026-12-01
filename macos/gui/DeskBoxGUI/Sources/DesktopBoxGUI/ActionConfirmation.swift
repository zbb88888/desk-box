import Foundation

/// M53：不可撤销的操作先确认。
///
/// 此前 Rm / Restart / Stop / Shutdown Daemon 都是一点即执行：Rm 就在 Stop 旁边，点错一次，
/// 沙箱连同里面的数据就没了；Shutdown Daemon 会结束所有沙箱，同样没有任何提示。
struct ConfirmationPrompt: Equatable, Identifiable {
    enum Target: Equatable {
        case sandbox(action: SandboxAction, sandboxId: String)
        case shutdownDaemon
    }
    let target: Target
    let title: String
    let message: String
    /// 确认按钮上的字（说出要做的事，不用「OK」）。
    let confirmLabel: String

    var id: String {
        switch target {
        case .sandbox(let action, let sandboxId): return "\(action.rawValue):\(sandboxId)"
        case .shutdownDaemon: return "shutdown"
        }
    }
}

/// M78：「确认」这个动作到底算不算数。
///
/// 确认对话框是 SwiftUI 的 `.alert`。它把「对话框以哪个按钮结束」映射回按钮的动作——而这个映射
/// 在对话框被程序收起、或者两个对话框紧挨着出现的时候并不可靠：满载循环里抓到过，
/// 上一个对话框的收尾回调落在了**下一个**刚登记的确认上，而且触发的是「确认」那个按钮的动作——
/// 一次没有人点过的移除被提交了出去（M56 里「退出时 daemon 收到过一次 rm」是同一类）。
/// 所以按钮的动作不直接执行，先过这道闸。
enum ConfirmationGate {
    /// 对话框出现之后至少这么久，「确认」才算数。人做不到在这个时间内读完并点下去；
    /// 程序性的误触发（上面说的那种）都发生在对话框出现后的几毫秒内。
    static let minimumVisibleSeconds: TimeInterval = 0.4

    enum Verdict: Equatable {
        /// 执行。
        case execute
        /// 这次确认不算数，并且把待确认的操作取消掉（安全的一侧：用户需要的话再点一次）。
        case cancel
        /// 这次回调与当前待确认的操作无关（是别的对话框的）：什么都不动。
        case ignore
    }

    static func verdict(pendingID: String?, expectedID: String?, shownAt: Date?, now: Date, quitting: Bool) -> Verdict {
        guard let pendingID else { return .ignore }
        if let expectedID, expectedID != pendingID { return .ignore }
        if quitting { return .cancel }
        guard let shownAt, now.timeIntervalSince(shownAt) >= minimumVisibleSeconds else { return .cancel }
        return .execute
    }
}

enum ActionConfirmation {
    /// 需要确认的行内操作返回提示；可以撤销 / 没有损失的操作返回 nil（直接执行）。
    static func prompt(for action: SandboxAction, sandboxId: String, state: String) -> ConfirmationPrompt? {
        let short = String(sandboxId.prefix(8))
        let target = ConfirmationPrompt.Target.sandbox(action: action, sandboxId: sandboxId)
        switch action {
        case .rm:
            let losing = state == "failed" || state == "stopped"
                ? "它的磁盘会被删除。"
                : "它会被立刻结束，沙箱里的数据（包括 /workspace 里没有取回的内容）会被删除。"
            return ConfirmationPrompt(target: target, title: "移除沙箱 \(short)…？",
                                      message: losing + "这个操作不能撤销。", confirmLabel: "移除")
        case .restart:
            return ConfirmationPrompt(target: target, title: "重建沙箱 \(short)…？",
                                      message: "Restart 会移除这台沙箱，再用同样的参数新建一台（新的 sandbox id）。沙箱里的数据不保留，这个操作不能撤销。",
                                      confirmLabel: "重建")
        case .stop:
            return ConfirmationPrompt(target: target, title: "停止沙箱 \(short)…？",
                                      message: "停止后的沙箱不能再启动，只能移除；里面正在运行的程序会被结束。想保留现场请用 Suspend。",
                                      confirmLabel: "停止")
        case .terminal, .console, .exec, .suspend, .resume:
            return nil
        }
    }

    /// Shutdown Daemon：名下没有沙箱时没有损失，直接执行。
    static func shutdownPrompt(sandboxCount: Int) -> ConfirmationPrompt? {
        guard sandboxCount > 0 else { return nil }
        return ConfirmationPrompt(target: .shutdownDaemon, title: "关闭 daemon？",
                                  message: "daemon 名下的 \(sandboxCount) 台沙箱会全部结束（suspended 的也不能再恢复）。这个操作不能撤销。",
                                  confirmLabel: "关闭 daemon")
    }
}
