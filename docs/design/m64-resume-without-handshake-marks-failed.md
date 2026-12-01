# M64：resume 之后 guest 不重新握手——沙箱标为 failed，不再永远停在 resuming

> **M75 更新**：屏幕解锁后，L9 在真机上跑通了（11 项通过）。核心路径已验证。测试脚本里有一处解析写错（restart 的输出格式），已改；另发现 resume 之后 console 输出到不了宿主（未修复，见 `m75-bound-guest-driven-host-state.md` §6）。

状态：**代码已写、单元测试通过，真机路径尚未验证**（屏幕锁定，VZ 拒绝恢复 VM 状态；这一条需要一次真实的 resume）。
`BuildRevision.current` 59 → 64。
关联 `m59-soak-all-suites-and-console-tail.md` §3（resume 偶发超时，原因未知）、`m45`（failed 沙箱的界面与 Restart）。

## 1. 问题

M56 与 M59 各出现过一次：VM 状态恢复成功、VM 在跑，但 guest 90 秒内没有重新握手。原因至今不知道。但不管原因是什么，**出现之后的处理是有缺陷的**：

- 沙箱永远停在 `resuming`；
- 快照在 VZ 恢复成功的那一刻已经删除——不能再 resume；
- 没有控制连接——exec / 终端 / stats 都做不了；
- 界面上 `resuming` 属于「未知状态」，只给 Console 和 Rm，没有任何说明，也没有 Restart。

## 2. 做法

- `VZRuntime.markResumeHandshakeFailed`：仍在 `resuming` 时标为 failed，并记下原因 `guest did not re-handshake after resume`（沿用 M45 的状态说明通道，`ps` 第 6 列）。已经不在 `resuming`（刚好握手成功，或已被移除）则不动。
- daemon 的 resume：等握手**超时**时调用它，并把报错改写成 `DBX-RESUME-NO-HANDSHAKE`——说明 VM 已恢复、guest 没有重新握手、沙箱已标为 failed、快照已用掉、可以 restart 或 rm；原始的超时信息（握手停在哪一步、console 结尾）作为 `underlying` 保留。被取消（正在 rm）或 daemon 停机导致的等待中止不走这条路。
- GUI：这个原因码有自己的标题；failed 行的说明写的是「恢复之后 guest 没有重新连上……不能再次 Resume」，而不是「控制进程已退出」。行内操作与其它 failed 沙箱相同（Console / Restart / Rm）。
- 故障注入夹具新增 `/workspace/.dbx-test-no-reconnect`：控制通道断开后不再重连。用来让这种情况按需发生。

## 3. 验证

**已验证**（锁屏下能做的）：
- 单元测试（`swift test` 479 全绿，新增 1 条用例 + 2 处扩充）：只有超时才被改写，取消 / 停机 / VM 自己停了 / 锁屏拒绝都不是；改写后的消息带着原始线索且没有控制字符；GUI 的标题规则（排在 `DBX-BOOT-*` 之前，因为消息里带着底层的 `DBX-BOOT-TIMEOUT`——第一版排在后面，被单元测试抓到）；failed 行的说明文字。
- `e2e-control-loss.sh` L9 在锁屏下走到的部分：故障能布置、suspend 成功、锁屏时 resume 被系统拒绝且沙箱仍为 suspended、没有遗留沙箱。

**没有验证**（4 项记为锁屏跳过）：
- resume 以 `DBX-RESUME-NO-HANDSHAKE` 失败；
- 沙箱被标为 failed 并带原因；
- 之后的请求立刻以 `DBX-GUEST-CONTROL-LOST` 失败、再次 resume 被拒绝；
- restart 能重建出一台可用的沙箱。

也就是说，**这一轮改动的核心路径一次都没有在真机上跑过**。L9 的断言已经写好，解锁之后跑 `./scripts/e2e-control-loss.sh` 即可验证。

## 4. 诚实边界

- 我在核心路径没有真机验证的情况下提交了这段产品代码。理由：改动只在「resume 等握手超时」这一个分支里生效，而这个分支此前的结果是一台永远卡住的沙箱；最坏情况（标记逻辑有错）不会比现状更糟。但「不会更糟」是推断，不是验证。
- **这没有解决 guest 为什么不重新握手**；它只是让这种情况出现时有一个可理解、可恢复的结果。
- 标为 failed 之后那台 VM 仍在运行，直到 Restart / Rm。
- 握手等待的期限仍是 90 秒（`DBX_BOOT_TIMEOUT_SECONDS` 可调，下限 5）。L9 最初设成 5 秒，结果连首次引导都超时——这台机器上首次引导要 5 秒左右（等内核的随机数初始化），改成了 12 秒。
- guest 源码又多了一段仅测试用的代码，`macos/guest-candidate`（M63 刚重建的）再次不对应当前源码的摘要；本轮 Docker Hub 又连不上，没有重建。功能上与当前源码的正式构建相同。
- 全量回归连续第六轮是锁屏下的不完整结果。
