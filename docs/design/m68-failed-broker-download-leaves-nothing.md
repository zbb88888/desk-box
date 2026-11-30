# M68：失败的 broker 下载不留下空文件，也不清空已有的同名文件

状态：已完成（guest 源码 + 宿主的能力报告；用补丁版夹具在真机上验证）。`brokerVersion` 3 → 4。
屏幕仍然锁定：全量回归不完整（本轮改动不涉及 suspend / resume）。
关联 `m43`（broker 应答带真实结果）、`m37`（/workspace 下的安全打开）、`m51`（doctor）。

## 1. 问题

沙箱里的程序用 `brokerreq <url>` 经宿主的 broker 下载文件，落点是 `/workspace/inbound/<url 的最后一段>`。guest 在**收到请求的那一刻**就把目标文件打开并截断，然后才去问宿主。于是：

- 下载被策略拒绝 / 上游 404 / 超时 / 控制通道断开——目标位置留下一个**空文件**。`brokerreq` 的退出码是对的（M43），但按文件是否存在来判断的程序会被骗；
- 那里原本有一个同名的好文件（上一次成功下载的）——它已经**被清空了**。一次失败的重新下载毁掉了之前的结果。

这一条从 M43 起就在待办里（「失败下载留空文件」）。

## 2. 做法

**guest**：下载写进同目录下的临时文件 `.dbx-part-<请求号>`，成功收齐之后才 `renameat` 到目标位置；失败、超时、控制通道断开时删掉临时文件，目标位置不动。

- 目录仍然逐级 `O_NOFOLLOW` 打开（新增 `ws_open_dir_beneath`）；临时文件用 `O_CREAT|O_EXCL|O_NOFOLLOW` 创建；
- 目标位置上已有的对象必须是「只有一个硬链接的普通文件」或者不存在——请求时检查一次（符号链接 / FIFO 照旧在 guest 里就被拒绝），改名前再检查一次（下载期间被换掉的话不改名，报错）；`renameat` 替换的是目录项本身，不跟随符号链接；
- 改名失败时应答 `ERR cannot move the download into place`，而不是 `OK`。

**宿主**：`GuestCapabilityReport` 新增一项发现（`brokerVersion < 4`，可靠性类）：`doctor` 与 GUI 的 Stats 面板会对旧一些的 guest 说明这个问题。

## 3. 验证

`e2e-broker-exec.sh` B6（补丁版夹具，`brokerVersion` 4；7 项）：

| 场景 | 结果 |
| --- | --- |
| 被策略拒绝的下载（新文件名） | 退出码 8；目标位置没有文件；没有 `.dbx-part-*` 残留 |
| 目标位置已有同名文件（workload 自建的 inbound），下载被拒绝 | 原文件内容原样保留 |
| 目标位置是 workload 放的符号链接 | 在 guest 里就被拒绝（`cannot open target`）；链接指向的文件没有被触碰；没有残留 |
| 成功的下载，目标位置已有同名文件 | 完整替换（577 字节，与宿主直接下载的大小相同）；没有残留 |
| 上游 404，落点正是刚下载好的那个文件 | 那个文件仍是 577 字节 |

**修复前的表现**有真机对照：同一个套件跑在 `macos/guest-candidate`（按 M63 的源码构建，`brokerVersion` 3）上，打印 `KNOWN-DEFECT：下载失败后 /workspace/inbound 里留下了空文件 brand-new.txt`。

`e2e-doctor.sh`：补丁版 guest 没有任何发现；候选（broker 3）被如实报告为「较新但不是最新：缺 1 项」，`--strict` 退出码 3；旧 guest 的发现从 6 条变为 7 条。为此 D2 / D4 不再假定「不是旧 guest 就一定没有发现」。

单元测试（`swift test` 480 全绿，新增 1）：broker 3 的 guest 只缺这一项；旧 guest 7 项；当前 guest 无发现。

## 4. 诚实边界

- **`macos/guest-candidate` 现在确实落后于源码了**（不只是摘要对不上）：它没有这一轮的修复。Docker Hub 本轮仍然连不上，没能重建。`doctor` 对它的报告是对的。**不要安装现在这份候选。**（M69 更新：候选已按含本修复的源码重建。）
- 本机现有的旧 guest（broker 1）连 `brokerreq` 都会把控制面打挂（M42 的旧缺陷），B6 在它上面不运行。
- bootstrap 进程自己崩溃 / 被杀时，正在写的 `.dbx-part-*` 会留在 inbound 里；下一次分配到同一个请求号时会先删掉同名残留，其余的不会被清理。
- 临时文件与目标在同一个目录，改名是原子的；但 inbound 是 workload 自己建的时候，它可以在下载期间对这个目录做任何事（那是它自己的目录）。能保证的是：guest 不会跟着符号链接写到 inbound 之外，也不会把半截内容放到目标名字下。
- 没有测试「控制通道在下载中途断开」和「超时」这两条失败路径上的清理（代码走的是同一个 `broker_finish_slot`）。
- 全量回归第十轮是锁屏下的不完整结果；M64 的核心路径仍未在真机上跑过。
