# M76：resume 之后 console 继续有输出

状态：已完成。`BuildRevision.current` 75 → 76。屏幕解锁：全量回归完整。
关联 `m75-bound-guest-driven-host-state.md` §6（这个缺陷是在那里发现的）、`m59`（resume 偶发超时）、`m20`（suspend / resume）。

## 1. 问题

resume 之后，guest 写到 console 的内容**一个字节都到不了宿主**：

- GUI 的 Console 面板在 resume 之后不再更新；
- M59 / M64 加的「超时时把 console 结尾记下来」看不到 resume 之后发生的任何事——所以它回答不了 M59 留下的那个问题（resume 偶发超时的时候，guest 到底有没有发现连接断了）。

M75 里我试了两种修法（给配置里的端口换一对新管道；在恢复运行的设备上重新设置 attachment），都没有效果。

## 2. 原因与做法

guest 的 console 是 hvc0。Virtualization.framework 里有两种方式提供它：

- `configuration.consoleDevices` + 一个 `isConsole` 的端口（多端口的 virtio console 设备）——**此前用的是这个**；
- `configuration.serialPorts` + `VZVirtioConsoleDeviceSerialPortConfiguration`。

两者在 guest 里看起来一样。区别在 save / restore 之后：前者恢复出来的 VM 里，guest 写到 console 的内容被丢掉；后者照常工作，沿用同一个 attachment 即可，不需要任何重连的动作。

改成后者。一处改动，四行。

（为什么前者不行，我没有查到文档上的说法；这是实测的结论。）

## 3. 验证

探针（改动前后各跑一次，同样的步骤：建沙箱 → suspend → resume → 取 console）：

| | resume 之前 | resume 之后 |
| --- | --- | --- |
| 改动前 | 407 字节 | 407 字节（最后一行仍是首次握手的 `hello sent`） |
| 改动后 | 407 字节 | 534 字节（多出 `control channel lost, reconnecting` / `secure channel up` / `hello sent`） |

真机 E2E：
- `e2e-lifecycle-persistence.sh` 新增 1 项：恢复后 console 里有 guest 的重新握手（`control channel lost, reconnecting`，且 `hello sent` 出现两次）；
- `e2e-control-loss.sh` L9：M75 里降级成 `KNOWN-DEFECT` 的那条断言恢复为硬断言——超时那一刻记进 daemon 日志的 console 结尾里，有 guest 在 resume 之后打的 `control channel lost, reconnecting` 与 `TEST FAULT — not reconnecting`。

也就是说，**现在的诊断能回答「guest 有没有发现连接断了」了**。

带着新的诊断，在 CPU 满载下把三个做 suspend / resume 的套件各循环了 14 次（`e2e-cli-and-instance.sh`、`e2e-lifecycle-persistence.sh`、`e2e-daemon-concurrency.sh`）：42 次全部通过，resume 偶发超时没有再出现。

全量 `e2e-all.sh`：现有 guest 与候选 guest 各一遍，见 §4 与证据文件。`swift test` 509 全绿。

## 4. 诚实边界

- **resume 偶发超时（M56 一次、M59 一次）仍然没有查清**，只是下次出现时能看到 guest 那一侧的情况了。42 次满载循环没有复现，不等于它不存在。
- 这个缺陷从 M20（suspend / resume 引入）起就在：两个多月里 Console 面板在 resume 之后一直是不更新的，没有任何测试看过「resume 之后的 console」。
- GUI 的 Display 会话（`DisplayWindow.swift`）用的仍是 `consoleDevices`。它不做 suspend / resume，不受影响；没有改。
- 已经处于 suspended 状态的沙箱是用旧的配置保存的；它们只存在于旧 daemon 的内存里，换新 daemon 时本来就不能恢复，不存在兼容问题。
- 我没有验证「console 换成串口形式」对图形模式（`--graphics`）有没有影响；`e2e-all` 里用 GPU 内核的套件通过了。
