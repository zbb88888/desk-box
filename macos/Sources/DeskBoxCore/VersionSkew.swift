import Foundation

/// M51：让「正在运行的东西比当前代码旧」由产品自己说出来。
///
/// 这个项目里同时在跑的有三层：客户端（CLI / GUI）、常驻的 daemon、每台沙箱里的 guest 资产。
/// daemon 可以连续运行几个星期，guest 资产要显式重建——它们落后于代码时，缺的可能是崩溃修复或安全修复，
/// 而此前没有任何界面会告诉你。

// MARK: - daemon

/// daemon 对 `info` 请求的应答。
public struct DaemonInfo: Sendable, Codable, Equatable {
    /// 构建修订号（见 BuildRevision.current）。
    public let revision: Int
    public let pid: Int32
    public let startedAtUtc: String
    public let sandboxCount: Int

    public init(revision: Int, pid: Int32, startedAtUtc: String, sandboxCount: Int) {
        self.revision = revision
        self.pid = pid
        self.startedAtUtc = startedAtUtc
        self.sandboxCount = sandboxCount
    }
}

public enum BuildRevision {
    /// 这份代码的修订号。**每个改动了 daemon 行为的里程碑加一**（数值取里程碑编号）。
    public static let current = 77

    /// 值得在「daemon 较旧」的提示里点名的修复：(引入它的修订号, 一句话)。
    /// 只列用户能感受到的——崩溃、挂死、数据或隔离问题。
    /// `severe`：崩溃 / 挂死 / 安全边界——提示里优先点名。
    public static let notableDaemonFixes: [(revision: Int, summary: String, severe: Bool)] = [
        (24, "一个卡住的客户端会阻塞所有请求", true),
        (33, "终端关闭后无法再次打开", false),
        (37, "workspace 同步在校验与推送之间可被替换成符号链接", true),
        (43, "guest 控制进程退出后请求要等到超时才失败", false),
        (46, "终端大量输出时 daemon 可能崩溃，名下所有沙箱一起丢失", true),
        (49, "监听 socket 失效时 daemon 以 100% CPU 空转", true),
        (56, "机器忙时 resume 偶尔被拒绝（storage device attachment is invalid）", false),
        (57, "suspended 的沙箱仍然占着全部 guest 内存", false),
        (58, "guest 应答后立刻退出时，已收到的应答被当成「沙箱失去响应」丢弃", false),
        (64, "resume 之后 guest 没有重新握手时，沙箱永远停在 resuming", false),
        (72, "broker 会跟随跳转：allowlist 内的主机可以把请求带到 allowlist 之外（含宿主的环回 / 内网地址）", true),
        (75, "daemon 的内存随终端输出一直增长（审计记录不清理）；不停发帧的 guest 可以把 daemon 撑垮", true),
        (76, "resume 之后 Console 不再更新（guest 的 console 输出到不了宿主）", false),
        (77, "broker 的 allowlist 不限端口：放行一个主机等于放行它的所有端口", false),
    ]

    /// 空间有限的地方（GUI 提示条）点名哪几条：严重的优先，同级里新的优先。
    public static func headlineFixes(daemonRevision: Int?, limit: Int = 3) -> [String] {
        let missing = notableDaemonFixes.filter { daemonRevision == nil || $0.revision > daemonRevision! }
        // 写成显式的数组与闭包：CI 上较旧的编译器对这里的 `reversed()` / key path 推断不出类型。
        let severe: [String] = Array(missing.filter { $0.severe }.map { $0.summary }.reversed())
        let minor: [String] = Array(missing.filter { !$0.severe }.map { $0.summary }.reversed())
        return Array((severe + minor).prefix(limit))
    }

    public enum Skew: Equatable, Sendable {
        case same
        /// daemon 比客户端旧。`daemonRevision == nil`：它连 `info` 请求都不认识（早于 M51）。
        case daemonOlder(daemonRevision: Int?)
        case daemonNewer(daemonRevision: Int)
    }

    public static func skew(daemonRevision: Int?, clientRevision: Int = current) -> Skew {
        guard let daemonRevision else { return .daemonOlder(daemonRevision: nil) }
        if daemonRevision == clientRevision { return .same }
        return daemonRevision < clientRevision ? .daemonOlder(daemonRevision: daemonRevision)
                                               : .daemonNewer(daemonRevision: daemonRevision)
    }

    /// daemon 缺少的、值得点名的修复。daemon 不认识 `info` 时无从知道它具体多旧：列出全部。
    public static func missingFixes(daemonRevision: Int?) -> [String] {
        notableDaemonFixes.filter { daemonRevision == nil || $0.revision > daemonRevision! }.map(\.summary)
    }

    /// 给人看的一句话；没有偏差时为 nil。
    public static func note(for skew: Skew) -> String? {
        switch skew {
        case .same:
            return nil
        case .daemonOlder(let revision):
            let which = revision.map { "修订 \($0)" } ?? "早于修订 \(current)，不认识版本查询"
            return "正在运行的 daemon 比这个客户端旧（\(which)；客户端是修订 \(current)）。"
                + "新的修复要重启 daemon 才生效——重启会结束它名下的所有沙箱。"
        case .daemonNewer(let revision):
            return "正在运行的 daemon（修订 \(revision)）比这个客户端（修订 \(current)）新；请更新客户端。"
        }
    }

    /// daemon 的拒绝文本是不是「不认识 info 这个请求」（旧 daemon 的固定措辞）。
    public static func isUnknownInfoRejection(_ message: String) -> Bool {
        message.contains("unknown kind=info")
    }
}

// MARK: - guest

/// 这台沙箱的 guest 资产缺少的一项修复 / 能力。
public struct GuestFinding: Sendable, Equatable, Codable {
    public enum Severity: String, Sendable, Codable {
        /// 沙箱内的程序可以借此破坏隔离或让沙箱失去响应。
        case isolation
        /// 结果不正确 / 会挂住。
        case reliability
        /// 少一个功能。
        case feature
        /// 这是测试夹具。
        case testOnly
    }
    public let id: String
    public let severity: Severity
    public let summary: String

    public init(id: String, severity: Severity, summary: String) {
        self.id = id
        self.severity = severity
        self.summary = summary
    }
}

/// guest 经 stats 上报的能力字段（M52：与线上类型解耦——GUI 有自己的一套线上类型）。
public struct GuestCapabilities: Sendable, Equatable {
    public var workspaceSyncVersion: Int?
    public var execOutputVersion: Int?
    public var execCancelVersion: Int?
    public var brokerVersion: Int?
    public var childFdsVersion: Int?
    public var testFaults: Bool?

    public init(workspaceSyncVersion: Int? = nil, execOutputVersion: Int? = nil, execCancelVersion: Int? = nil,
                brokerVersion: Int? = nil, childFdsVersion: Int? = nil, testFaults: Bool? = nil) {
        self.workspaceSyncVersion = workspaceSyncVersion
        self.execOutputVersion = execOutputVersion
        self.execCancelVersion = execCancelVersion
        self.brokerVersion = brokerVersion
        self.childFdsVersion = childFdsVersion
        self.testFaults = testFaults
    }
}

public enum GuestCapabilityReport {
    /// 由 guest 经 stats 上报的能力字段推断它缺什么。旧 guest 不上报的字段按「没有」处理。
    public static func findings(for stats: SandboxStats) -> [GuestFinding] {
        findings(for: GuestCapabilities(workspaceSyncVersion: stats.workspaceSyncVersion, execOutputVersion: stats.execOutputVersion,
                                        execCancelVersion: stats.execCancelVersion, brokerVersion: stats.brokerVersion,
                                        childFdsVersion: stats.childFdsVersion, testFaults: stats.testFaults))
    }

    public static func findings(for stats: GuestCapabilities) -> [GuestFinding] {
        var findings: [GuestFinding] = []
        if (stats.childFdsVersion ?? 0) < 1 {
            findings.append(.init(id: "child-fds", severity: .isolation,
                summary: "沙箱里的程序的 stdin 就是控制通道：读 stdin 的命令会挂住，一行 `echo x >&0` 就能让这台沙箱 failed（M46）"))
        }
        if (stats.brokerVersion ?? 1) < 2 {
            findings.append(.init(id: "broker-control-plane", severity: .isolation,
                summary: "沙箱里的程序可以经 broker 入口杀掉 guest 的控制进程；在 exec 里调用 brokerreq 会卡到超时（M42）"))
        }
        if (stats.workspaceSyncVersion ?? 1) < 2 {
            findings.append(.init(id: "workspace-receiver", severity: .isolation,
                summary: "workspace 接收端会跟随沙箱里预置的符号链接（guest 内提权）；宿主因此拒绝「运行过程序之后」的再次同步（M37）"))
        }
        if (stats.execOutputVersion ?? 1) < 2 {
            findings.append(.init(id: "exec-output", severity: .reliability,
                summary: "exec 的输出被截到 1023 字节；输出超过 64KB 时命令卡到超时（M39）"))
        }
        if (stats.brokerVersion ?? 1) < 3 {
            findings.append(.init(id: "broker-result", severity: .reliability,
                summary: "brokerreq 在下载被拒绝 / 失败时仍然返回 0（M43）"))
        }
        if (stats.brokerVersion ?? 1) < 4 {
            findings.append(.init(id: "broker-partial", severity: .reliability,
                summary: "broker 下载失败（被策略拒绝 / 上游出错 / 超时）时，/workspace/inbound 里留下空文件；那里原有的同名文件会被清空（M68）"))
        }
        if (stats.execCancelVersion ?? 0) < 1 {
            findings.append(.init(id: "exec-cancel", severity: .feature,
                summary: "不支持取消在途的 exec（Ctrl-C / Cancel 只会让客户端退出）（M41）"))
        }
        if stats.testFaults == true {
            findings.append(.init(id: "test-faults", severity: .testOnly,
                summary: "这是带故障注入的测试夹具，不要用于正式用途（M46）"))
        }
        return findings
    }

    /// 是否有需要用户尽快处理的问题（隔离 / 可靠性）。
    public static func needsAttention(_ findings: [GuestFinding]) -> Bool {
        findings.contains { $0.severity == .isolation || $0.severity == .reliability || $0.severity == .testOnly }
    }
}
