import SwiftUI
import UniformTypeIdentifiers

/// M22+ hotfix：显式 AppDelegate，保证 terminate 永不被挂起（即便 display VM 在跑）。
final class DeskBoxAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // M30：仅当设置了 DBX_GUI_SELFTEST 时启用（见 GUISelfTest）。
        GUISelfTest.shared?.start()
        // M31：Dock 菜单的 Quit、注销/关机、`NSRunningApplication.terminate()` 发来的都是 quit AppleEvent，
        // 默认处理是 `NSApp.terminate`——有 sheet 时同样无效（并且会卡住系统注销）。改由 AppQuit 处理。
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleQuitAppleEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
    }

    @objc func handleQuitAppleEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        // AppleEvent 处理器在主线程上被调用。
        MainActor.assumeIsolated { AppQuit.quit() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        GUISelfTest.shared?.noteTerminating(path: .terminate)
        // 通知各持有者（display VM / 临时私盘）做同步清理；daemon 是独立进程，不随 GUI 退出。
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: sender)
        return .terminateNow
    }
}

@main
struct DeskBoxGUIApp: App {
    @NSApplicationDelegateAdaptor(DeskBoxAppDelegate.self) private var appDelegate
    @StateObject private var daemonManager = DaemonProcessManager()
    @StateObject private var viewModel = SandboxViewModel()

    var body: some Scene {
        WindowGroup("Desk Box") {
            DockerMainView(daemonManager: daemonManager, viewModel: viewModel)
                .frame(minWidth: 760, minHeight: 480)
        }
        .commands {
            // M31：Quit 必须经 AppQuit（先收起 sheet 再 terminate）。系统默认的 `terminate:` 菜单项在
            // 窗口挂着 sheet 时是个空操作——见 AppQuit 的说明。由 scripts/e2e-gui-app.sh 的 G2/G7/G8 守住。
            CommandGroup(replacing: .appTermination) {
                Button("Quit Desk Box") { AppQuit.quit() }
                    .keyboardShortcut("q", modifiers: .command)
            }
        }
        MenuBarExtra("Desk Box", systemImage: "shippingbox") {
            MenuBarStatusView(viewModel: viewModel, daemonManager: daemonManager)
        }
        .menuBarExtraStyle(.window)
    }
}

final class SandboxViewModel: ObservableObject, @unchecked Sendable {
    @Published var sandboxes: [SandboxInfo] = []
    @Published var busy = false
    @Published var errorText: String? = nil
    /// 一次性 exec 的输出（移入 viewModel：exec 必须离主线程，@State 不便跨线程回写）。
    @Published var execOutput: String = ""
    /// M51：正在运行的 daemon 与这个 App 的修订不一致时的说明（nil = 一致，或还没查）。
    /// M56：这个进程里经 `submit` 发出过的请求种类（按顺序）。供自检在退出时核对
    ///「有没有发出不该发的请求」——请求是在后台线程发的，光看 daemon 一侧收到了什么会漏掉来不及发出去的。
    private(set) var submittedKinds: [String] = []
    /// M53：等用户确认的操作（nil = 没有）。
    @Published var pendingConfirmation: ConfirmationPrompt? {
        didSet { if pendingConfirmation?.id != oldValue?.id { pendingShownAt = pendingConfirmation == nil ? nil : Date() } }
    }
    /// M78：当前这个确认是什么时候登记的（见 ConfirmationGate）。
    private(set) var pendingShownAt: Date?
    @Published var daemonSkewNote: String?
    /// 最近一次查到的 daemon 修订号（nil = 没查到 / daemon 不认识版本查询）。
    @Published var daemonRevision: Int?
    private var daemonSkewChecked = false
    /// M41：正在执行 exec 的沙箱（nil = 没有在途的 exec）；Cancel 按钮据此启用。
    @Published var execRunningSandboxId: String?
    /// M41：最近一次取消请求的结果说明。
    @Published var execCancelNote: String = ""

    let client: DaemonSocketClient

    init(client: DaemonSocketClient = DaemonSocketClient(sockPath: DaemonSocketClient.defaultSockPath())) {
        self.client = client
    }

    func refresh(completion: (@MainActor @Sendable () -> Void)? = nil) {
        self.busy = true
        let client = self.client
        DispatchQueue.global().async {
            do {
                let response = try client.send(DaemonRequest(kind: "ps"))
                DispatchQueue.main.async {
                    self.sandboxes = response.sandboxes ?? []
                    self.busy = false
                    self.errorText = nil
                    MainActor.assumeIsolated {
                        self.checkDaemonSkewIfNeeded()
                        completion?()
                    }
                }
            } catch {
                let line = DaemonErrorPresenter.present(error).logLine
                DispatchQueue.main.async {
                    self.sandboxes = []
                    self.busy = false
                    self.errorText = line
                    // daemon 不在了：下次连上的可能是另一个（重启过的）daemon，重新检查一次。
                    self.daemonSkewChecked = false
                    self.daemonSkewNote = nil
                    MainActor.assumeIsolated { completion?() }
                }
            }
        }
    }

    // MARK: - M53：不可撤销的操作先确认

    /// 行内操作的统一入口（主列表与菜单栏弹窗共用）。需要确认的操作只登记，不发请求。
    /// - Returns: true = 已直接提交；false = 在等确认（或这是一个纯界面动作）。
    @discardableResult
    func request(_ action: SandboxAction, sandboxId: String, daemonManager: DaemonProcessManager?) -> Bool {
        let state = sandboxes.first { $0.sandboxId == sandboxId }?.state ?? ""
        if let prompt = ActionConfirmation.prompt(for: action, sandboxId: sandboxId, state: state) {
            pendingConfirmation = prompt
            return false
        }
        guard let request = SandboxRowActions.request(for: action, sandboxId: sandboxId) else { return false }
        submit(request, label: "\(action.rawValue) \(sandboxId)", daemonManager: daemonManager)
        return true
    }

    /// 「Shutdown Daemon」。
    @discardableResult
    func requestShutdown(daemonManager: DaemonProcessManager) -> Bool {
        if let prompt = ActionConfirmation.shutdownPrompt(sandboxCount: sandboxes.count) {
            pendingConfirmation = prompt
            return false
        }
        daemonManager.stopDaemon()
        refresh()
        return true
    }

    /// 用户确认了：执行登记的那一个操作。
    /// - Parameters:
    ///   - expecting: 发起这次确认的那个对话框对应的提示（按钮动作传入）。与当前待确认的不是同一个就什么都不做。
    ///   - now: 仅测试用。
    func confirmPending(expecting expectedID: String? = nil, now: Date = Date(), daemonManager: DaemonProcessManager?,
                        completion: (@MainActor @Sendable (Result<DaemonResponse, Error>) -> Void)? = nil) {
        // M56 / M78：见 ConfirmationGate。（confirmPending 只会在主线程上被调用：按钮动作 / 自检。）
        let quitting = MainActor.assumeIsolated { AppQuit.isQuitting }
        switch ConfirmationGate.verdict(pendingID: pendingConfirmation?.id, expectedID: expectedID,
                                        shownAt: pendingShownAt, now: now, quitting: quitting) {
        case .ignore:
            return
        case .cancel:
            LogStore.shared.append("confirmation ignored (too soon after it appeared, or the app is quitting); nothing was done")
            pendingConfirmation = nil
            return
        case .execute:
            break
        }
        guard let prompt = pendingConfirmation else { return }
        pendingConfirmation = nil
        switch prompt.target {
        case .sandbox(let action, let sandboxId):
            guard let request = SandboxRowActions.request(for: action, sandboxId: sandboxId) else { return }
            submit(request, label: "\(action.rawValue) \(sandboxId)", daemonManager: daemonManager, completion: completion)
        case .shutdownDaemon:
            daemonManager?.stopDaemon()
            refresh()
        }
    }

    /// - Parameter expecting: 同 confirmPending——别的对话框晚到的「取消」不取消当前这一个。
    func cancelPending(expecting expectedID: String? = nil) {
        if let expectedID, expectedID != pendingConfirmation?.id { return }
        pendingConfirmation = nil
    }

    // MARK: - M51：daemon 是否比这个 App 旧

    /// 每次连上 daemon 只问一次（旧 daemon 不认识 `info`，会在它的日志里记一行拒绝——不能每 3 秒问一遍）。
    private func checkDaemonSkewIfNeeded() {
        guard !daemonSkewChecked else { return }
        daemonSkewChecked = true
        let client = self.client
        DispatchQueue.global().async {
            let result: Result<DaemonResponse, Error>
            do { result = .success(try client.send(DaemonRequest(kind: "info"))) } catch { result = .failure(error) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if case .success(let response) = result { self.daemonRevision = response.info?.revision }
                    switch DaemonSkewNote.evaluate(result) {
                    case .note(let text): self.daemonSkewNote = text
                    case .retryLater:
                        self.daemonSkewNote = nil
                        self.daemonSkewChecked = false
                    }
                }
            }
        }
    }

    // MARK: - M32：操作逻辑（此前散落在 DockerMainView 的私有方法里，无法测试也无法被自检驱动）

    /// 「Run New Sandbox」对应的请求。
    static func runRequest(manifestPath: String) -> DaemonRequest {
        var request = DaemonRequest(kind: "run")
        request.manifestPath = manifestPath
        return request
    }

    /// 各类请求的客户端读超时（秒）。
    /// `run` / `resume` / `restart` 要等 guest 引导（daemon 侧上限 90s）；此前一律 30s，
    /// 引导稍慢时界面先超时、报「没有有效响应」，而 daemon 其实随后成功了。
    static func timeoutSeconds(forKind kind: String) -> Int {
        switch kind {
        case "run", "resume", "restart": return 150
        case "exec", "wsSync": return 120
        default: return 30
        }
    }

    /// 提交一个会改变状态的请求（run / suspend / resume / restart / stop / rm）。
    /// 网络 I/O 在后台线程；结果在主线程回写（日志、输出区、列表刷新），然后调用 completion。
    /// - Parameter daemonManager: 只有「连不上」才把它标记为 stopped（被拒绝说明 daemon 活着）。
    func submit(_ request: DaemonRequest, label: String, daemonManager: DaemonProcessManager?,
                completion: (@MainActor @Sendable (Result<DaemonResponse, Error>) -> Void)? = nil) {
        let client = self.client
        let kind = request.kind
        submittedKinds.append(kind)
        let timeout = Self.timeoutSeconds(forKind: kind)
        DispatchQueue.global().async {
            let result: Result<DaemonResponse, Error>
            do { result = .success(try client.send(request, timeoutSec: timeout)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let response):
                        if let newId = response.sandboxId { LogStore.shared.append("\(kind): \(label) -> \(newId)") }
                        else { LogStore.shared.append("\(kind): \(label)") }
                    case .failure(let error):
                        let shown = DaemonErrorPresenter.present(error)
                        LogStore.shared.append("\(kind) \(shown.severity.rawValue): \(shown.logLine)")
                        self.execOutput = "\(shown.logLine)\n\(shown.detail)"
                        if (error as? DaemonClientError)?.indicatesDaemonUnreachable ?? false {
                            daemonManager?.status = .stopped
                        }
                    }
                    self.refresh { completion?(result) }
                }
            }
        }
    }

    /// 「Exec」：把输入框里的一行命令分词后执行，结果写入 `execOutput`。
    func exec(sandboxId: String, commandLine: String, daemonManager: DaemonProcessManager?,
              completion: (@MainActor @Sendable (Result<DaemonResponse, Error>) -> Void)? = nil) {
        let argv: [String]
        do { argv = try ExecCommandLine.argv(from: commandLine) }
        catch {
            execOutput = "命令行无法解析：\(error.localizedDescription)"
            MainActor.assumeIsolated { completion?(.failure(error)) }
            return
        }
        guard !argv.isEmpty else {
            execOutput = "argv empty"
            MainActor.assumeIsolated { completion?(.failure(DaemonClientError.weird("argv empty"))) }
            return
        }
        var building = DaemonRequest(kind: "exec")
        building.sandboxId = sandboxId
        building.argv = argv
        let request = building
        let client = self.client
        let timeout = Self.timeoutSeconds(forKind: "exec")
        execOutput = "running…"
        execRunningSandboxId = sandboxId
        execCancelNote = ""
        DispatchQueue.global().async {
            let result: Result<DaemonResponse, Error>
            do { result = .success(try client.send(request, timeoutSec: timeout)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.execRunningSandboxId = nil
                    switch result {
                    case .success(let resp):
                        self.execOutput = ExecOutputText.render(exitCode: resp.exitCode, stdout: resp.stdout,
                                                                stderr: resp.stderr, notices: resp.notices)
                    case .failure(let error):
                        let shown = DaemonErrorPresenter.present(error)
                        self.execOutput = "\(shown.logLine)\n\(shown.detail)"
                        if (error as? DaemonClientError)?.indicatesDaemonUnreachable ?? false {
                            daemonManager?.status = .stopped
                        }
                    }
                    completion?(result)
                }
            }
        }
    }

    /// M41：「Cancel」——取消正在运行的那条命令。结果写入 `execCancelNote`
    ///（成功时命令本身的结果会照常出现在 `execOutput` 里，带着取消之前的输出）。
    func cancelExec(completion: (@MainActor @Sendable (Bool) -> Void)? = nil) {
        guard let sandboxId = execRunningSandboxId else {
            execCancelNote = "没有正在运行的命令"
            MainActor.assumeIsolated { completion?(false) }
            return
        }
        var building = DaemonRequest(kind: "execCancel")
        building.sandboxId = sandboxId
        let request = building
        let client = self.client
        execCancelNote = "正在取消…"
        DispatchQueue.global().async {
            let result: Result<DaemonResponse, Error>
            do { result = .success(try client.send(request, timeoutSec: 15)) }
            catch { result = .failure(error) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    switch result {
                    case .success(let resp):
                        self.execCancelNote = resp.stdout ?? "exec cancelled"
                        completion?(true)
                    case .failure(let error):
                        let shown = DaemonErrorPresenter.present(error)
                        self.execCancelNote = "\(shown.logLine)\n\(shown.detail)"
                        completion?(false)
                    }
                }
            }
        }
    }
}



/// M17：菜单 bar 加活动列表动作。
struct MenuBarStatusView: View {
    @ObservedObject var viewModel: SandboxViewModel
    @ObservedObject var daemonManager: DaemonProcessManager

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Desk Box", systemImage: "shippingbox").font(.headline)
                Spacer()
                Circle().fill(daemonManager.status == .connected ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(daemonManager.status == .connected ? "daemon on" : "daemon off").font(.caption)
            }
            Divider()
            Text("Sandboxes: \(viewModel.sandboxes.count)").font(.caption)
            if viewModel.sandboxes.isEmpty {
                Text("(none)").font(.caption).foregroundColor(.secondary)
            } else {
                ForEach(viewModel.sandboxes, id: \.sandboxId) { sb in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(sb.sandboxId.prefix(13) + "…").font(.system(.caption2, design: .monospaced))
                        HStack(spacing: 8) {
                            Text(sb.state).font(.caption2).foregroundColor(.secondary)
                            Spacer()
                            // M50：按状态启用（与主列表同一份规则）。
                            ForEach(MenuBarSandboxActions.available(forState: sb.state)) { action in
                                Button(action.label.lowercased()) { perform(action, id: sb.sandboxId) }.buttonStyle(.link)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            Divider()
            Button("Open Desk Box") {
                NSApp.activate(ignoringOtherApps: true)
                if let window = NSApp.windows.first { window.makeKeyAndOrderFront(nil) }
            }
            Button("Quit") { AppQuit.quit() }
        }
        .padding(12)
        .frame(width: 260)
        .onAppear { viewModel.refresh() }
    }

    private func perform(_ action: SandboxAction, id: String) {
        // M50：走主界面同一个入口（SandboxViewModel.submit）——错误会被显示和记录，完成后刷新列表。
        // 此前这里直接往 socket 发请求并吞掉错误，被 daemon 拒绝时界面上什么都不发生。
        // M53：需要确认的操作由主窗口弹出确认（弹窗在失去焦点时会关闭，放不住一个对话框）。
        if !viewModel.request(action, sandboxId: id, daemonManager: daemonManager) {
            NSApp.activate(ignoringOtherApps: true)
            if let window = NSApp.windows.first(where: { $0.canBecomeMain }) { window.makeKeyAndOrderFront(nil) }
        }
    }
}
