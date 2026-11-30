# M60：把前几轮「只有推断、没有测试」的两处补上真机 / 单元验证

状态：已完成（屏幕仍然锁定：全量回归不完整，resume 超时无法继续追）。没有改产品行为（`BuildRevision.current` 仍是 59）。
关联 `m59-soak-all-suites-and-console-tail.md` §5、`m56-flake-hunt.md` (h)。

## 1. 背景

这一轮开始时屏幕仍是锁定的，resume 相关的工作（M59 §3 的超时）做不了。于是补两处此前文档里写着「没有测试」的地方。

## 2. 引导超时报错里的 console 结尾——真机验证

M59 修了「报错里的 console 结尾其实是开头」，但只有单元测试：真机上做不出「console 有输出、又超时」的场景（超时下限 5 秒，正常引导不到 2 秒）。

**做法**：guest bootstrap 新增一个**仅测试用**的编译开关 `-DDBX_TEST_BOOT_DELAY_SECONDS=N`——打一行 `TEST delaying the handshake`，握手之前先睡 N 秒。正式构建不定义它，那段代码不存在。补丁版夹具新增 `slowboot` 变体（N=20）。

`e2e-boot-and-cancel.sh` A7（8 项）：引导超时设为 5 秒，跑这台夹具——
- run 以 `DBX-BOOT-TIMEOUT … within 5s` 失败；
- 报错里的 console 线索以 guest 打出的最后一行结尾，是用 ` ⏎ ` 分开的最后几行；
- daemon 日志逐行记下 console 的结尾，最后一行就是 guest 的最后一行；
- 报错写明握手停在 `pending/notConnected`；
- 超时的沙箱没有留在列表里。

**变异检查**：把切行与截断改回 M59 之前的写法 → 两项失败，报错里的 console 线索正是内核最早的那几行、没有分行——与 M59 里看到的那条无用报错一模一样。已还原。

## 3. 关掉终端马上再开——顺序的单元测试

M56 (h) 把「关闭」「打开」两个请求排到同一个串行队列上，当时没有测试。

`PtyLifecycleOrderTests`：对一个记录请求的假 daemon，连续 25 轮「关掉上一个终端、紧跟着打开下一个」，daemon 收到的必须严格是 open、close、open、close……

**变异检查**：改回并发队列 → 3 次运行全部失败，每次 22–30 处顺序颠倒。也就是说，M56 之前「打开」先于「关闭」到达并不罕见；真实 daemon 上它之所以很少出错，是因为多数时候 daemon 处理得够快。已还原。

## 4. 验证汇总

| 项目 | 结果 |
| --- | --- |
| `swift test` | 478 全绿（新增 1） |
| `e2e-boot-and-cancel.sh` | 57 项（新增 8） |
| 全量 `e2e-all.sh` | **屏幕锁定**：见证据文件（无失败但不完整） |

## 5. 诚实边界

- **全量回归仍是锁屏下的不完整结果**；resume 相关断言连续第二轮没有被验证。M57 的「suspend 释放 VM」与 M56 的 resume 改动上一次在解锁状态下完整验证是在 M58。
- **resume 偶发超时（M59 §3）没有进展**，原因同上。
- guest 源码因此变了（只多了一段 `#ifdef` 的测试代码）。`macos/guest-candidate` 是按更早的源码构建的，功能上与当前源码的正式构建相同，但摘要不再对应当前源码；重建候选需要 Docker，本轮没有做。
- A7 用的是夹具 guest，不是正式资产。它验证的是宿主的报错逻辑；正式 guest 上引导真的卡住时 console 长什么样，取决于卡在哪里。
