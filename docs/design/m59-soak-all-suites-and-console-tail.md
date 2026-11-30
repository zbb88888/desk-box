# M59：把其余套件也放到满载下跑；报错里的「console 结尾」其实一直是开头

状态：部分完成。修掉一个存在已久的诊断缺陷；resume 偶发超时**重现了一次但仍未查清**（原因见 §3）。
`BuildRevision.current` 58 → 59（只改了诊断输出）。
关联 `m58-soak-tool-and-three-more-races.md`、`m56-flake-hunt.md` (f)、`m26`（引导诊断）。

## 1. 其余 24 个套件的满载循环

M56–M58 只循环了 GUI 套件。这一轮用 `e2e-soak.sh` 把 `e2e-all.sh` 里其余 24 个套件各跑 2 次（CPU 满载）：

- 23 个套件 2/2 通过；
- `e2e-cli-and-instance.sh` 第 1 次失败：并发 sweep 下 suspend 之后 resume 以 `DBX-BOOT-TIMEOUT`（90 秒）失败——就是 M56 (f) 那个只出现过一次、没有查清的问题。

## 2. 查这次失败时发现的缺陷：console「结尾」是开头

失败现场留下来了，但报错里的 console 线索是内核最早的几行日志——对一个引导了很久之后才出的问题毫无帮助。原因有两层：

1. `BootDiagnostics` 用 `$0 == "\n" || $0 == "\r"` 切行。serial console 的行尾是 CRLF，而 Swift 把 `"\r\n"` 当成**一个**字符，它两个都不等于——整段 console 被当成一行；
2. 这「一行」再被从头截到 300 字。

所以 M26 以来所有 `DBX-BOOT-TIMEOUT` / `DBX-BOOT-FAILED(vm-…)` 报错里的「console 最后几行」，在真实的 guest 上给出的都是 console 的**开头**。同一个切行方式也用在根因分类里：能判定出原因（比如 kernel panic），但引用的「证据」是 console 开头 200 字，而不是出事的那一行。单元测试一直用 `\n` 构造输入，所以没有发现。

**修复**：
- 按 `Character.isNewline` 切行（分类与结尾摘要两处）；
- 摘要超长时保留结尾；
- 超时时把握手走到了哪一步（`last status: resuming/notConnected` 之类）写进报错，并把 console 结尾 12 行逐行写进 daemon 日志。

**验证**：`BootDiagnosticsTests` 新增 CRLF 输入的用例（摘要、分类证据、逐行结尾）；`e2e-boot-and-cancel.sh` 新增 1 项（超时报错与 daemon 日志里都有 `last status`）。`swift test` 477 全绿。

## 3. resume 超时：仍未查清

有了这次的现场，仍然回答不了关键问题——**guest 有没有发现连接断了**（console 结尾有没有 `control channel lost, reconnecting`）——因为当时的报错正是被 §2 的缺陷截掉了结尾。现在的诊断能回答它了，但要等它再出现一次。

而这一轮没法继续追：**排查到一半屏幕锁上了**，锁屏期间 VZ 拒绝恢复 VM 状态，所有 resume 都以 `DBX-RESUME-HOST-LOCKED` 失败。（那次失败本身不是锁屏造成的：锁屏时的报错是 `DBX-RESUME-HOST-LOCKED`，不是超时；不过它发生在屏幕即将锁上之前不久，两者有没有关系我不知道。）

已知的事实只有：VZ 恢复成功、VM 已 resume、此后 90 秒 guest 没有重新握手；至今出现 2 次（M56 一次，本轮一次），都在 CPU 满载下。

一个我考虑过但**没有做**的缓解：超时后用同一份快照再恢复一次。不安全——第一次恢复出来的 VM 已经带着磁盘跑了一段时间，磁盘状态已经走到了内存快照的前面，再恢复一次会让文件系统与内存不一致。

## 4. 验证汇总

| 项目 | 结果 |
| --- | --- |
| `swift test` | 477 全绿（新增 1） |
| 24 个套件 × 2（满载） | 47/48；1 次 resume 超时（未查清） |
| `e2e-boot-and-cancel.sh` | 49 项（新增 1） |
| 全量 `e2e-all.sh` | **屏幕锁定**：无失败，但 resume 相关断言未验证（退出码 3，不完整）。见证据文件 |

## 5. 诚实边界

- **本轮的全量回归是在锁屏下跑的，不完整。** 本轮只改了诊断输出，没有碰 resume 的逻辑；但「没有回归」这句话对 resume 相关的断言不成立，它们这一轮没有被验证。
- 「报错里是 console 的结尾」只有单元测试（用 CRLF 构造的输入）。我试过做一个真机用例（把引导超时压到 2 秒），但超时下限是 5 秒，而正常引导不到 2 秒，做不出「有 console 输出又超时」的场景，放弃了。
- §2 意味着此前文档里引用过的那些超时报错的 console 片段（包括 M56 (f) 的）都是 console 开头，不能当作「出事时 guest 在做什么」的依据。
- resume 超时未解决（§3）。
- 候选 guest 本轮没有重跑。
