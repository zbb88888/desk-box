# M62：强制退出（第 3 级）时 Display 会话同样被清理

状态：已完成（屏幕仍然锁定：全量回归不完整；Docker Hub 仍不可达）。产品行为没有变化。
关联 `m61-quit-fallback-levels-verified.md` §5 第 3 条。

## 1. 背景

M61 确认了：sheet 不响应「收起」广播时，退出靠的是 `AppQuit` 的第 3 级——自己做清理后退出进程，不经过 `applicationShouldTerminate`。当时留了一条没验证的：Display 会话有一台在 GUI 进程里跑的 VM 和一块放在 `$TMPDIR` 的会话私盘，正常退出时靠 willTerminate 通知清理；第 3 级是自己补发这条通知的，清理在这条路上是否完整没有测过。

## 2. 做法与结果

自检场景 `display-stuck`：Display sheet 开着、display VM 在跑，主界面不响应收起广播，然后 ⌘Q。

`e2e-gui-app.sh` G16（6 项）：
- 对照：会话私盘在运行期间出现；发 ⌘Q 时 sheet 开着、VM 在跑；
- App 经第 3 级强制退出（rc=0）；
- 会话私盘被清除；
- display VM 的宿主进程随 App 一起退出，没有留下孤儿 VM；
- 没有遗留 GUI 进程。

**变异检查**：去掉第 3 级里补发 willTerminate 通知的那一行 → 会话私盘残留（harness 的收尾把它删掉并记为 LEAK）。已还原。

## 3. 验证汇总

| 项目 | 结果 |
| --- | --- |
| `swift test` | 478 全绿 |
| `e2e-gui-app.sh` | 99 项通过（新增 6），另有 2 项因锁屏跳过 |
| 全量 `e2e-all.sh` | **屏幕锁定**：见证据文件（无失败但不完整） |

## 4. 诚实边界

- **全量回归连续第四轮是锁屏下的不完整结果**；resume 相关断言没有被验证，resume 偶发超时（M59 §3）没有进展。
- 候选 guest 仍未重建（Docker Hub 本轮开始时仍然连不上）。
- 「没有孤儿 VM」看的是宿主上 VM 进程的数量没有比启动前多；本机同时有别的 VM 在跑，这个判断是相对的。
- display VM 是随进程退出被系统回收的，不是被有序停机的——正常退出路径上也是如此（没有改变）。
- 应用级模态面板（`runModal`）不响应广播的情况仍然没有测。
