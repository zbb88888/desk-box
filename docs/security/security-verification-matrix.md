# 安全验证追踪矩阵

状态：测试计划基线；§2 为各阶段的历史结论，**当前自动化证据见 §2.1**
日期：2026-10-23（§2.1 更新于 2026-11-25，M37）

## 1. 使用方式

本矩阵把威胁模型中的十项安全不变量映射到责任组件、自动化验收和发布证据。状态只能使用：

- `未实现`：控制尚未实现；
- `已实现待验证`：代码存在，但证据不完整；
- `已验证`：指定平台、版本和构建的测试通过并保留证据；
- `阻断`：测试失败或证据过期，禁止发布。

文档评审、单元测试数量和所采用项目的声誉都不能替代“已验证”证据。任何关键控制变更都会使关联证据过期。

## 2. 追踪矩阵

| ID | 安全不变量 | 主要责任组件 | 最低自动化验收 | 必需证据 | 责任角色 | 初始状态 |
| --- | --- | --- | --- | --- | --- | --- |
| INV-01 | 强隔离任务始终位于独立 VM | Controller、VZ/HV Adapter | 后端识别、禁用/故障注入、禁止静默降级 | 两平台实体机日志、运行时 backend attestation | 平台负责人 | **macOS 已验证（M0-M2-3）**——VZ VM 为硬边界，并对 sandbox/失败路径做 fail-closed。Windows Hyper-V 侧纳入 M2-4 骨架与合约锁定（M2-4a），真机复核重点环节仍由 Windows 宿主机出样复核。 |
| INV-02 | 不同凭据域不共享 guest kernel | Scheduler、Controller | 并发创建、身份/工作区/grant 组合属性测试 | 调度决策记录、跨域攻击报告 | 控制面负责人 | **M23 已验证（macOS）**——凭据域成为一等概念（`domains.json` → 域 = broker 策略 + 凭据表 + 额外信任的 release key），域写进 COW lease（旁挂 `.domain` 标记）、registry、快照 AAD、daemon 会话与调度决策记录。跨域路径全部 fail-closed：会话（`DBX-DOMAIN-SESSION-MISMATCH`）、快照（`snapshot-domain-mismatch`，且篡改域会让 AEAD 解密失败）、COW（`cow-domain-mismatch`）、未声明域/非法 schema/路径穿越。`e2e-credential-domains.sh` 21/21 + `CredentialDomainTests` 11/11（域×工作区×grant 属性矩阵：clone 路径与 VM 实例标识全局唯一、跨域两两 gate 拒绝、域 A 凭据 canary 在域 B 侧零出现）。诚实边界：不做同域内多沙箱共享 kernel（每沙箱仍独立 VM）；不覆盖宿主内存取证；域隔离防的是沙箱越权，不防宿主用户。 |
| INV-03 | 长期真实凭据不进入 sandbox | Credential Broker、日志、snapshot | Canary secret 扫描环境、文件、内存转储、COW、日志、snapshot | 扫描报告与人工取证记录 | 身份安全负责人 | **M2-3a + M19 已验证（macOS）**——凭据只在宿主侧 `broker-credentials.local`（gitignored）驻留，注入只达白名单 host；仅响应体被推入 guest（凭据本身不进 worker 文件系统/日志）。M19 补 canary corpus（`security-corpus-canary.sh` 6/6）：canary 值注入宿主凭据表后，guest 文件系统 / 进程环境 / serial 控制台 / 宿主 daemon 日志 / APFS COW 盘全部零出现，且对照组（宿主凭据文件自身）确有 canary。剩余边界：不做完整内存 dump 取证；多凭据域隔离仍属 M23。 |
| INV-04 | 所有外部访问经过宿主策略 | Network Broker、Platform Adapter | 互联网/私网/loopback/link-local/metadata、DNS rebinding、redirect、DoH/QUIC 绕过 | 网络 corpus 结果、packet capture 摘要 | 网络安全负责人 | **M2-3a/M2-3b + M19 已验证（macOS）**——沙箱默认零网络设备；出站只经宿主 broker：域不在 allowlist、非 HTTPS 或超出响应上限均拒；guest 内 AF_UNIX + kind 21/22/23 在线请求与响应回传同规则适用（真机双路径 exit=0）。M19 补两层 corpus：宿主策略层 32 条断言（明文 HTTP / allowlist 外 / 环回 / 云 metadata / 通配 / DNS rebinding 含多 A 记录与 IPv4-mapped / redirect 目标 / 响应上限）；guest 侧 5 条断言（仅 lo 且 DOWN / 出站 connect 失败 / 无 DNS 配置 / VZ networking none）。**M72 更正**：上面「redirect 目标」那一条只检查了策略对跳转目标的判定，没有检查 broker 会不会对跳转目标做判定——M72 之前它不会（URLSession 自动跟随跳转，allowlist 内的主机可以把请求带到 allowlist 之外，含宿主环回 / 内网）。此前把 redirect 记为已验证是错的。M72 起 broker 逐跳重新过策略门，由 `BrokerRedirectTests`（本地真实 HTTP 服务，含修复前对照）与 `e2e-broker-exec.sh` B7（真实网络）验证。Windows phase 已移出路线图。 |
| INV-05 | 宿主文件仅来自显式工作区授权 | Workspace Sync | 路径、链接、ADS、大小写、Unicode、TOCTOU、并发替换 | 两平台文件系统 corpus 结果 | 数据面负责人 | **M2-1 部分已验证（macOS）**——`launch --workspace` 是显式快照推送（guest 进程不能任意访问宿主文件）：buildSnapshot 阶段 reject 任何越出 root 或包含 symlink 的路径，且 file-count/total/per-file 限额 fail-closed；传输通过默认加密的 record channel分块；guest 侧 SHA-256 与 host manifest 完全一致（`ws-verify ok` 已回归）。TOCTOU/Unicode/ADS corpus 以及 Windows phase 仍由 M2-4 交付。 |
| INV-06 | OCI metadata 不能扩权 | OCI Service、WorkloadSpec Compiler、Guest Policy | 恶意 config/layer、privileged/device/mount/capability/BPF 拒绝、setuid/whiteout/路径与链接滥用、解压炸弹 | Parser fuzz、BPF 越权测试与拒绝审计 | OCI 负责人 | **M2-2a + M18 部分已验证（macOS）**——M18 在 exec 子进程上加装 Landlock（路径白名单：`/workspace`/`/tmp`/`/run`/`/dev` 可写，`/bin`/`/sbin`/`/usr`/`/lib`/`/etc`/`/proc` 只读执行）+ seccomp-bpf deny-list（`mount`/`ptrace`/`bpf`/`unshare`/`keyctl` 等 → EPERM），实测 12/12 断言通过；`OciPolicyValidator` fail-closed 拒收：cwd 越出 /workspace、uid 非 nobody、privileged、mount 越出 workspace、绝对路径 mount source、env DBX_ 与保留名、oci.root 越出 bundle、空 argv；guest 侧运行时证据（uid=65534、cwd=/workspace)。恶意 layer corpus、setuid/whiteout 攻击、解压炸弹与真实 runc 集成仍由 M2-2b 交付。 |
| INV-07 | 控制通道绑定具体 VM 身份 | Controller、`execd`、VZ Socket/HVSock Adapter | 串线、证书篡改、旧 nonce/token/snapshot、版本降级 | 协议测试和独立密码学评审 | 控制通道负责人 | **M1-2 已验证（macOS VZ）**——Hello/Ack boot 绑定 + X25519 ephemeral + HKDF-SHA256 + ChaChaPoly AEAD 加密 record channel；`bootstrap=tlsAuthenticated` → `running`；旧 boot 材料无法产生合法 `sessionID`；`--allow-plaintext` 仅在显式开发模式下。 |
| INV-08 | 资源和生命周期由宿主强制 | Controller、Platform Adapter、guest cgroup | CPU/内存/磁盘/PID/日志耗尽、卡死关机、崩溃恢复 | 压力测试与孤儿资源清单 | Runtime 负责人 | **M1-3/M1-4/M2-2b 已验证（macOS）**——exec/PTY child 均为 nobody 65534 + rlimit 上限 + no_new_privs + env-cwd 白名单 + timeout kill 上线进程组；exec 子进程进一步 clone-NEWPID/NEWNS/NEWUTS/NEWIPC + cgroup v2 限额（cpu.max=50%、memory.max=256MiB、pids.max=64）fail-closed。M18 追加内核级纵深：Landlock 路径白名单 + seccomp-bpf deny-list，与 namespaces/cgroup 串联且 fail-closed（`e2e-kernel-hardening.sh` 12/12）。M21 补齐资源统计上报：guest cgroup v2 → 加密通道 `statsRequest/statsResponse` → daemon `stats` → CLI/GUI，`e2e-resource-stats.sh` 7/7（CPU 压力后 `cpuUsageUsec` 增长、内存写入后 `memoryCurrentBytes` 不下降、未知沙箱 fail-soft 不崩 daemon）。注：本内核 root cgroup 不暴露 `memory.current`/`pids.current`，分别以 `memory.stat(anon+file)` 回退与 `null` 如实上报，不做估算。 |
| INV-09 | 构建域与运行域隔离 | Builder Service、Artifact Import | Build secret canary、cache 跨构建、runtime 磁盘读取、产物篡改 | Builder 销毁和 artifact provenance | 构建供应链负责人 | **M1-5+M3+M5+M7+M8 部分已验证（macOS + CI）**——manifest 信任根已落地（Ed25519 签名 canonical payload + trusted-key 允许列表 + 防降级 + 默认拒绝未签名 manifest + `--allow-unsigned-manifest` 显式开发降级）；供给锁定/SBOM 已落地（下载 sha256 记录 + `guest/sbom.json` + `verify-sbom` fail-closed）；release 签名链骨架已落地（release-keys.json + active/retired/revoked/notBefore/notAfter + rotate/revoke CLI + `ManifestSigner.verify(manifest:chain:)` 路运作）。bit-for-bit 确定性 reproducibility 与公工发布管道仍属后续。 |
| INV-10 | 更新、持久化和销毁不复活权限 | Updater、Snapshot、Controller | 签名失败、降级、旧 snapshot、撤销后恢复、清理失败 | 更新/回滚/销毁故障注入报告 | 发布安全负责人 | **M20 已验证（macOS）**——VZ `saveMachineStateTo`/`restoreMachineStateFrom` 接入 daemon，快照磁盘态为 ChaChaPoly 密文（`0600`，AAD 绑定 sandboxID/bootID/manifestDigest/guestAssetVersion/keyID）；恢复前三道闸（manifestDigest 不符 / assetVersion 过旧 / key revoked）fail-closed；`e2e-lifecycle-persistence.sh` 15/15（含篡改快照被拒、恢复后 uid 仍 65534、二次 suspend/resume、rm 后快照零残留）。M20b 故障注入矩阵 6/6（run/exec/suspend 各阶段 `kill -9` 后 sweep 收敛、快照归零、重启不复活旧沙箱）；顺带修复「快照不参与 sweep」与「CLI sweep 绕过 runtime」两个真实缺口。剩余边界：撤销链路（release-keys revoked）真机串联回归、跨 macOS 版本快照兼容矩阵。 |

## 2.1 自动化真机 e2e 的当前证据（M36 起，由证据文件生成）

> 本节不是手写的结论，而是 `macos/scripts/e2e-evidence.py summarize --markdown` 对证据文件的输出。
> 重新生成：在干净的工作区执行 `cd macos && E2E_EVIDENCE_DIR=../docs/security/evidence ./scripts/e2e-all.sh`，
> 再对产出的文件运行 `summarize --markdown` 并替换下表。`e2e-evidence.py check <文件>` 的退出码：
> 0 = 可作为发布证据，3 = 无失败但不完整，1 = 失败或证据无效。

证据文件：[`evidence/e2e-20261130T234351Z-cb4f1f4.json`](evidence/e2e-20261130T234351Z-cb4f1f4.json)

证据：commit cb4f1f4 · 2026-11-30T23:43:51Z · macOS 27.2.1 (26B131) Mac14,6

| 不变量 | e2e 结果 | 相关套件 | 未验证的断言 |
| --- | --- | --- | --- |
| INV-01 | 通过 | m12-lifecycle | — |
| INV-02 | 不完整 | m27-cli-instance、m23-domains | m27-cli-instance: CLI sweep 持续并发下 3 轮 suspend/resume 全部成功<br>m27-cli-instance: 循环之后 exec 正常<br>m27-cli-instance: 快照目录除两份植入的在途文件外无残留<br>m23-domains: 同域恢复成功 |
| INV-03 | 不完整 | m35-permissions、m19-canary | m35-permissions: P4 resume 后数据仍在（恢复路径的临时文件走了新的写入方式）<br>m35-permissions: P4 resume 后快照目录为空（无遗留的解密临时文件） |
| INV-04 | 通过 | m19-network | — |
| INV-05 | 通过 | m37-workspace、m37-workspace-patched | — |
| INV-06 | 通过 | m18-kernel | — |
| INV-07 | 未覆盖 | — | — |
| INV-08 | 不完整 | m12-lifecycle、m24-concurrency、m26-boot-cancel、m27-cli-instance、m37-workspace、m37-workspace-patched、m39-exec-output、m39-exec-output-patched、m41-exec-cancel、m41-exec-cancel-patched、m42-broker-exec、m42-broker-exec-patched、m46-control-loss、m46-runtime-race、m51-doctor、m20b-fault-injection、m21-stats、m18-kernel、m17-gui-buttons | m24-concurrency: B resume 后 exec 正常<br>m27-cli-instance: CLI sweep 持续并发下 3 轮 suspend/resume 全部成功<br>m27-cli-instance: 循环之后 exec 正常<br>m27-cli-instance: 快照目录除两份植入的在途文件外无残留<br>m46-control-loss: L9 resume 在 0ms 后以 DBX-RESUME-NO-HANDSHAKE 失败（说明了 VM 已恢复、guest 没有重新握手）<br>m46-control-loss: L9 报错保留了握手停在哪一步（resuming/notConnected）<br>m46-control-loss: L9 daemon 日志里的 console 结尾显示 guest 确实发现了断连、但没有重连<br>m46-control-loss: L9 沙箱被标为 failed（不再停在 resuming）<br>m46-control-loss: L9 ps 带上了原因<br>m46-control-loss: L9 之后的请求 0ms 内以 DBX-GUEST-CONTROL-LOST 失败<br>m46-control-loss: L9 再次 resume 被拒绝<br>m46-control-loss: L9 restart 重建出一台可用的新沙箱 |
| INV-09 | 通过 | m34-release-cli、m38-guest-install | — |
| INV-10 | 不完整 | m34-release-cli、m24-concurrency、m27-cli-instance、m35-permissions、m20-persistence、m20b-fault-injection | m24-concurrency: B resume 后 exec 正常<br>m27-cli-instance: CLI sweep 持续并发下 3 轮 suspend/resume 全部成功<br>m27-cli-instance: 循环之后 exec 正常<br>m27-cli-instance: 快照目录除两份植入的在途文件外无残留<br>m35-permissions: P4 resume 后数据仍在（恢复路径的临时文件走了新的写入方式）<br>m35-permissions: P4 resume 后快照目录为空（无遗留的解密临时文件）<br>m20-persistence: M57 resume 之后 VM 进程回来了<br>m20-persistence: 原始快照可恢复<br>m20-persistence: 恢复后状态 running<br>m20-persistence: 恢复后可以打开新终端（suspend 前的终端没有占住 pty）<br>m20-persistence: 恢复后状态保持且 uid 仍 65534（权限未复活）<br>m20-persistence: 二次 suspend 成功<br>m20-persistence: 二次 resume 成功 |

整体结论：无失败但不完整
不能作为发布证据：24 项断言因宿主锁屏未验证

**验证欠账**（`e2e-evidence.py debt`，见 `docs/design/m65-verification-debt.md`）：最新证据 2026-11-30T23:43:51Z（commit cb4f1f4）：24 条断言没有被验证，其中 9 条**没有任何一次被验证的记录**。
已连续 15 份证据不完整；上一份完整通过的证据：commit 15c0346（2026-11-30T11:36:20Z）。
（无法逐条对比「没有执行到的断言」：上一份完整证据是 M66 之前生成的，没有记录通过了哪些断言。）

| 没有被验证的断言 | 套件 | 上一次被验证 | 此后改动产品代码的提交 | 连续未验证的运行 |
| --- | --- | --- | --- | --- |
| G10 Stop 先确认：点对话框里的「停止」→ stopped（沙箱停在 suspended，没有 Stop 可点） | m30-gui-app | **从未** | — | 24 |
| L9 resume 在 0ms 后以 DBX-RESUME-NO-HANDSHAKE 失败（说明了 VM 已恢复、guest 没有重新握手） | m46-control-loss | **从未** | — | 10 |
| L9 报错保留了握手停在哪一步（resuming/notConnected） | m46-control-loss | **从未** | — | 10 |
| L9 daemon 日志里的 console 结尾显示 guest 确实发现了断连、但没有重连 | m46-control-loss | **从未** | — | 10 |
| L9 沙箱被标为 failed（不再停在 resuming） | m46-control-loss | **从未** | — | 10 |
| L9 ps 带上了原因 | m46-control-loss | **从未** | — | 10 |
| L9 之后的请求 0ms 内以 DBX-GUEST-CONTROL-LOST 失败 | m46-control-loss | **从未** | — | 10 |
| L9 再次 resume 被拒绝 | m46-control-loss | **从未** | — | 10 |
| L9 restart 重建出一台可用的新沙箱 | m46-control-loss | **从未** | — | 10 |
| M57 resume 之后 VM 进程回来了 | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 原始快照可恢复 | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 恢复后状态 running | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 恢复后可以打开新终端（suspend 前的终端没有占住 pty） | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 恢复后状态保持且 uid 仍 65534（权限未复活） | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 二次 suspend 成功 | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 二次 resume 成功 | m20-persistence | commit 15c0346（2026-11-30） | 10 | 15 |
| 同域恢复成功 | m23-domains | commit 15c0346（2026-11-30） | 10 | 15 |
| B resume 后 exec 正常 | m24-concurrency | commit 15c0346（2026-11-30） | 10 | 15 |
| CLI sweep 持续并发下 3 轮 suspend/resume 全部成功 | m27-cli-instance | commit 15c0346（2026-11-30） | 10 | 15 |
| 循环之后 exec 正常 | m27-cli-instance | commit 15c0346（2026-11-30） | 10 | 15 |
| 快照目录除两份植入的在途文件外无残留 | m27-cli-instance | commit 15c0346（2026-11-30） | 10 | 15 |
| G10 Resume：恢复为 running，之后 exec 正常 | m30-gui-app | commit 15c0346（2026-11-30） | 10 | 15 |
| P4 resume 后数据仍在（恢复路径的临时文件走了新的写入方式） | m35-permissions | commit 15c0346（2026-11-30） | 10 | 15 |
| P4 resume 后快照目录为空（无遗留的解密临时文件） | m35-permissions | commit 15c0346（2026-11-30） | 10 | 15 |

**如何读这张表**

- 「e2e 结果」只说明自动化真机套件的结果。它不等于 §1 的 `已验证`——后者还要求双平台、独立评估等条件；
  但反过来，**e2e 结果不是「通过」的不变量，不能标为 `已验证`**。
- 「不完整」= 相关套件没有失败，但其中有断言因宿主登录会话锁屏而被跳过（Virtualization.framework 在锁屏期间
  拒绝恢复已保存的 VM 状态，见 `design/m27-host-robustness.md` §5）。归属按**套件**计：一个套件里只要有断言被跳过，
  它所支撑的全部不变量都记为不完整，哪怕被跳过的断言与其中某个不变量无关。这是有意的保守。
- 「不完整」的两种来源：宿主锁屏（依赖 resume 的断言），以及环境缺失（缺工具、没网络、缺资产——未验证清单里以 `[环境]` 开头，M44 起计入）。
- 「未覆盖」= `e2e-all.sh` 里没有套件为它提供证据。INV-07（控制通道）的证据来自 `swift test`，不在这张表里。
- 这份证据跑在本机**现有的（旧）guest 资产**上。正式构建的 guest 候选另外跑过一遍全量回归（0 失败，同样因锁屏不完整），
  记录在 `design/m38-guest-candidate.md` 与 `design/m39-exec-output.md`，没有单独的证据文件。
- INV-05 的「通过」包含两部分：旧 guest 上验证的是**宿主侧**边界与再次同步的闸门；guest 侧接收端的修复是在
  **补丁版 guest**（当前源码的 bootstrap，测试夹具）上验证的，不是在正式构建的 guest 资产上。见 `design/m37-workspace-sync-boundary.md` §6。

**自 M23 以来影响证据的变更（按 §1「任何关键控制变更都会使关联证据过期」）**

M24–M35 改动了生命周期、清理、快照、PTY、宿主侧状态文件与发布 CLI，并发现和修复了下列直接关系到不变量的问题。
受影响的不变量在 §2 表中的历史结论（「M20 已验证」等）描述的是当时的代码；当前代码以本节的证据为准。

| 不变量 | 发现并修复的问题 | 里程碑 |
| --- | --- | --- |
| INV-10 | 销毁 suspended 沙箱不删除其快照（加密 VM 状态残留到下一次 sweep） | M27 |
| INV-10 | `sweep` 读脏 `errno` 把活沙箱判为孤儿并删除其 COW 盘；崩溃清理遗漏域标记；跨进程 sweep 删除在途快照临时文件 | M24 / M27 |
| INV-10 | suspend 中途失败后沙箱停在 `suspending`，无法恢复也无法继续使用 | M28 |
| INV-10 / INV-09 | `publish` 等命令静默忽略拼错的选项，防回滚下限可被悄悄放宽；私钥文件 0644 | M34 |
| INV-03 / INV-10 | 沙箱盘、快照密钥、明文 VM 状态临时文件的保密性依赖父目录与 umask | M35 |
| INV-08 | daemon 串行处理导致生命周期操作互相阻塞；拆除操作要等在途 exec；第二个 daemon 可抢占 socket；终端关闭后 guest 内 shell 不退出 | M24 / M26 / M27 / M33 |
| INV-02 | `rm` 不比对声明的凭据域 | M27 |
| INV-08 | exec / pty 的子进程继承 bootstrap 的全部文件描述符：workload 的 stdin 就是控制通道（一行 `echo x >&0` 让沙箱 failed；读 stdin 的命令挂住并吃掉宿主的帧）。AEAD 记录层使其无法伪造合法帧。**修复在 guest 源码里，本机现有 guest 资产尚未重建** | M46 |
| INV-08 | 宿主 runtime 的状态访问并不在串行队列上（`queue.async { Task {…} }`），终端大量输出 + 轮询时 daemon 崩溃，名下所有沙箱一起丢失 | M46 |
| INV-08 | workload 经 guest 内的 broker 入口杀掉自己沙箱的控制面（向已关闭的对端回写触发 SIGPIPE；阻塞读；exec 期间不受理）。**修复在 guest 源码里，本机现有 guest 资产尚未重建**，旧 guest 上宿主无法缓解 | M42 |
| INV-05 | 快照校验与推送之间的 TOCTOU：推送阶段按路径重新读取文件（跟随符号链接、不比对摘要） | M37 |
| INV-06 / INV-08 | guest 的 workspace 接收端以 root 跟随 workload 预置的符号链接（guest 内从 uid 65534 提权到 root；VM 边界不受影响）；文件变短后重新同步残留旧内容。**修复在 guest 源码里，本机现有 guest 资产尚未重建**，在此之前由宿主闸门（`DBX-WS-RESYNC-UNSAFE`）挡住默认路径 | M37 |

按 §6 的发布规则，在得到一份 `check` 退出码为 0 的证据之前，INV-02、INV-03、INV-08、INV-10 应按 `已实现待验证` 对待。

## 3. 跨组件发布套件

除矩阵中的专项测试外，每个候选 release 必须执行：

1. **Contract suite**：同一 `SandboxRuntime` 用例分别运行在 VZ 和 Hyper-V。
2. **恶意 workload suite**：以 guest 普通用户、container root 和模拟 guest root 三种权限执行。
3. **故障注入 suite**：在 create、boot、handshake、run、suspend、resume、stop 和 destroy 各阶段终止宿主或 guest 组件。
4. **供应链 suite**：验证 app、guest asset、OCI artifact、`execd` fork 的签名、digest、SBOM 和最低安全版本。
5. **隐私 suite**：扫描遥测、普通日志、诊断包和 crash report 是否包含禁止数据。
6. **兼容 suite**：Claude Code、Codex、dsh、Git 和受支持包管理器执行实际任务，同时验证权限未扩大。
7. **UX 安全 suite**：验证授权提示、拒绝、撤销、超时和低保障模式标识不会误导用户。

## 4. 测试隔离级别

| 测试层级 | 运行位置 | 用途 | 是否可作为发布安全证据 |
| --- | --- | --- | --- |
| 单元/属性测试 | 普通 CI | Parser、策略和状态机逻辑 | 仅部分 |
| 模拟 adapter 测试 | 普通 CI | 生命周期故障与跨平台 contract | 仅部分 |
| Guest 集成测试 | 嵌套或专用 runner | `execd`、containerd、runc、策略 | 仅部分 |
| 实体平台 E2E | 受控 Apple Silicon / Windows 设备 | 真实 hypervisor、网络、磁盘、恢复 | 是，必需 |
| 对抗与 fuzz | 隔离实验环境 | 越权、逃逸面、parser 和协议 | 是，必需 |
| 独立安全评估 | 外部或独立团队 | 设计与实现盲点 | 是，发布前必需 |

模拟器、mock 或嵌套虚拟化通过，不能替代目标硬件上的 VZ/Hyper-V 结果。

## 5. 证据记录格式

每次测试证据至少包含：

- 不变量 ID、测试 ID 和稳定名称；
- Git commit、构建 digest、guest manifest digest 与策略版本；
- OS 版本、补丁级别、硬件型号和 hypervisor 配置；
- 前置条件、执行命令或自动化入口；
- 起止时间、退出码、断言和脱敏日志位置；
- 创建的资源、逆序清理结果和孤儿检查；
- 失败原因、关联 issue、责任人与复验日期。

证据应签名或存入不可静默覆盖的 CI artifact。含敏感信息的原始日志必须加密并设置最短保留期。

## 6. 发布规则

- 十项不变量任一不是 `已验证`，不得发布强隔离模式。
- 任一测试出现 fail open、跨域访问、长期凭据泄露或清理后权限复活，状态立即设为 `阻断`。
- 高危漏洞修复会使受影响证据失效，必须重跑相关专项与跨组件套件。
- 平台系统升级、guest kernel/runtime 升级、Broker 协议变化和 `execd` rebase 必须触发影响分析。
- Windows 与 macOS 分别判定；一个平台通过不能替另一个平台背书。
- 性能回归不能通过关闭安全控制解决。

## 7. 文档到证据的追踪

- Host、VM 边界、Guest 或跨边界责任变化：更新[双层统一安全体系](../design/two-layer-security-model.md)并标记受影响不变量。
- 架构组件或边界变化：更新总体架构并标记受影响不变量。
- 安全目标变化：先更新威胁模型，再更新本矩阵。
- 技术替换或保障等级变化：新增 ADR。
- 平台 API 结论：记录在平台能力矩阵并附 POC 证据。
- Broker、控制通道和 Workspace Sync 结论：更新对应详细设计与测试 ID。

在自动化框架建立前，本矩阵所有条目保持 `未实现`；不能因为文档写明控制措施而提前改为 `已验证`。| INV-09-M11 | 发布管道在固定 commit+key 下 byte-idempotent payload 能被产生（channel+sbom 严格缀同；manifest 加签不 deterministic 已明文点确认必须同 key 可验证） | INV-09 | Static analysis; CI idempotent-release job（可怕造的双重重传流程+产物下载+证明性 byte compare） | DebianReproducibleBuilds; distroless build idempotency patterns; TUF pipeline idempotency | **bmc macOS 实际运行=`CI run 40174086648` 中 idempotent-release job 整体 Pass** | macOS CI | **CI 绿（2026-10-25），payload-equivalent，channel 等完全一致** |
| INV-09-M11b | CryptoKit Ed25519 签名是 hedged / non-deterministic 必须被验证工程文档化；任何要求 sig 而 deterministic 的一任性要求不依赖 Apple CryptoKit | INV-09 | 直接事实证律阶 expériment/research注 | Hedged Ed25519 (RFC 8032 variant) per CryptoKit implementation notes; boundary documentation in design/conclusion | **揭自定义 → 实测；同 key+同 canonical payload 两次签名不同** | macOS | **实测证实 (surfaced in M11 诊断过程)** |
