# M57：suspend 释放 VM；M56 那个退出挂起查清了——LogStore 在后台线程发变更通知导致死锁

状态：已完成（另有 1 次新的偶发失败未查清，见 §5）。daemon 行为有变化：`BuildRevision.current` 56 → 57。
关联 `m56-flake-hunt.md`（§4 的 (g)、§6 的最后一条）、`m20`（suspend / resume）。

## 1. suspended 的沙箱不再占着 guest 内存

**问题**：suspend 把 VM 状态加密落盘之后，那台 paused 的 `VZVirtualMachine` 一直留到 resume 或 rm。宿主上它的 VM 进程还在，guest 的全部内存照样占着——「挂起」并没有把内存还给宿主。（M56 的 resume 缺陷也源于此：resume 时两台机器并存。）

**做法**：快照落盘、状态转为 suspended 之后，关掉这台 VM 的控制连接、摘掉 delegate、`stop` 并等待完成。resume 本来就是用快照重建一台新的，不依赖旧的那台。停不掉不算 suspend 失败（快照完好；resume 时还会再试一次让它退场）。

**验证**：`e2e-lifecycle-persistence.sh` 新增 2 项——suspend 之后宿主上的 VM 进程（`com.apple.Virtualization.VirtualMachine`）少一个，resume 之后回来。变异检查：去掉 `stop` 那一行 → 这一项失败（进程数不变）；已还原。

## 2. 退出挂起的真因：LogStore

M56 留下一个没查清的挂起：关闭 daemon 之后 App 卡死。M56 加的诊断（杀掉之前先 `sample`）这一轮抓到了现场：

- 主线程：在收起确认对话框的布局里，等 SwiftUI 的视图图锁（`_MovableLockLock`）；
- 一个后台线程：`DaemonProcessManager.stopDaemon()` 的闭包 → `LogStore.append("shutdown ack …")` → SwiftUI 在**这个后台线程上**更新视图图 → 同步等主线程（`_MovableLockSyncMain`）。

两边互相等，永久卡死。根因是 `LogStore` 的存储是 `@Published`：它在赋值的那个线程上发变更通知，而 `append` 会从后台线程调用。这不是测试的问题——用户点 Shutdown Daemon 时同样可能卡死（概率低，取决于那一行日志与主线程布局是否撞上）。

**修复**：存储不再是 `@Published`；变更通知统一在主线程上发（`append` 末尾原本就有这一句）。

**验证**：`LogStoreThreadingTests`——从后台线程 append 50 行，变更通知没有一次是在后台线程上发出的。变异检查：把 `@Published` 加回去 → 50 次全部在后台线程发出，测试失败；已还原。修复后 CPU 满载下循环 GUI 套件 16 次全部通过（修复前本轮 20 次里出现 1 次）。

## 3. 顺带

- GUI 的「daemon 较旧」提示此前取「最近 3 条缺少的修复」——新加的小修复会把「daemon 可能崩溃」挤出去（本轮加第 8 条时单元测试发现）。改为严重的优先（`BuildRevision.headlineFixes`）。

## 4. 验证汇总

| 项目 | 结果 |
| --- | --- |
| `swift test` | 475 全绿（新增 3） |
| `e2e-lifecycle-persistence.sh` | 30 项（新增 2）；候选 guest 上同样通过 |
| `e2e-fault-injection.sh` | 6 项 |
| CPU 满载下循环 `e2e-gui-app.sh`（两处修复之后） | 16/16 |
| 全量 `e2e-all.sh`（不加负载） | 见证据文件 |

## 5. 诚实边界

- **本轮出现过 1 次新的、没有查清的失败**（满载，G12）：对刚建好的故障注入夹具沙箱执行「布置故障」那条 exec 时，返回「沙箱失去响应 [DBX-BOOT-PROOF-MISMATCH]」。我的循环脚本在我看明细之前就把现场删了（同样的失误第二次）。它不涉及 suspend / resume；猜测是夹具的「空闲时退出」在那条 exec 返回之前就触发了，未证实。之后 36 次满载运行没有再出现。（M58 更新：查清了，是宿主把已经收到的应答当成控制面丢失丢弃，有确定性复现，已修复。）
- **M56 (g) 的归因**：这一轮抓到的现场发生在点「关闭 daemon」的那一下，M56 那次是在其后的 ⌘Q。两者都在 `stopDaemon()` 的后台闭包运行期间，我认为是同一个死锁，但 M56 那次没有调用栈，不能完全确定。
- 「suspend 释放内存」验证的是 VM 进程退出，没有直接测量宿主内存。
- 我粗查了 GUI 里其它「后台闭包里直接改被观察属性」的地方，没有发现；这是一次文本扫描，不是证明。Thread Sanitizer 不报这类问题（它不是数据竞争，是在错误的线程上发通知）。
- 终端重开的顺序（M56 (h)）仍然没有单元测试。
