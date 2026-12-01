# Desk Box 设计文档

本目录记录 Desk Box 的首版架构基线、技术选型、安全契约和决策依据。

## 阅读顺序

1. [桌面 VM 沙箱架构](architecture/desktop-vm-sandbox.md)：描述实现拓扑、信任边界、宿主与来宾组件、生命周期和交付阶段。
2. [技术选型与取舍](research/technology-selection.md)：横向比较参考项目，解释其底层引擎以及采用、借鉴、延期或舍弃的原因。
3. [威胁模型与安全不变量](security/threat-model.md)：定义攻击者、受保护资产、安全不变量、控制措施和阻断发布的测试。
4. [最佳实践论证](research/best-practice-assessment.md)：说明该架构为何符合桌面沙箱最佳实践、为何不照搬云端方案，以及仍需哪些证据。
5. [ADR-0001](adr/0001-desktop-vm-sandbox-baseline.md)：简明记录已接受的架构决策。
6. [ADR-0002](adr/0002-macos-phase1-contract-and-vz-slice.md)：macOS Phase 1 契约与 VZ 垂直切片实现状态。

## 实施级设计

- [Host 与 Guest 双层统一安全体系](design/two-layer-security-model.md)：定义两层共用的身份、授权、资源、决策与审计语义，以及 Host、VM 边界、Guest 和跨边界协议的责任。
- [网络与凭据 Broker](design/network-credential-broker.md)：定义 Broker-only 出口拓扑、凭据边界、协议兼容矩阵和 POC 门槛。
- [控制通道与启动完整性](design/control-channel-security.md)：定义宿主/来宾身份绑定、握手、重放防护、版本和 snapshot 规则。
- [M1-2 控制通道 TLS 1.3 双向认证升级](design/m1-tls-channel-upgrade.md)：控制通道加密升级计划（ephemeral 密钥协商、session 绑定、libsodium guest、默认开启加密、fail-closed）。
- [M1-4 Guest PTY 支撑](design/m1-4-pty-support.md)：交互式 Agent 场景所需的 pseudo-TTY 分配、流式 I/O、resize 与关闭的设计与实现参考。
- [M1-5 Guest Manifest 签名与防降级](design/m1-5-manifest-signing.md)：Ed25519 信任根、canonical payload、显式允许列表与 `guestAssetVersion` 单调最低版本（fail-closed）。
- [M2 路线](design/m2-roadmap.md)：workspace sync → containerd/runc → Broker → Windows 后段的推进计划与审核要求。
- [M2-1 Workspace Sync](design/m2-1-workspace-sync.md)：显式授权 workspace 快照经加密 channel 推送，路径/符号链接/限额 fail-closed 与 guest 侧 SHA-256 终验。
- [M2-2 OCI workload 语义与策略门禁](design/m2-2-oci-workload.md)：OCI config.json 白名单子集、扩权字段 fail-closed 拒收、guest exec 受限 env/cwd 实施。
- [M2-3 网络与凭据 Broker](design/m2-3-network-credential-broker.md)：默认零网络下的宿主 broker、outbound policy allowlist、凭据不进 worker 与审计决策链。
- [M2-3b guest→host 在线 broker 通行](design/m2-3b-broker-online-channel.md)：guest 工作负载经 AF_UNIX + 加密 record channel 请求宿主 broker，响应落位 inbound-only。
- [M2-2b namespaces + cgroup v2](design/m2-2b-isolation-layers.md)：exec 子进程 kernel namespace 隔离 + cgroup v2 cpu/memory/pids 限额，fail-closed 拒绝降级。
- [M2-4 Windows Hyper-V](design/m2-4-windows-hyperv.md)：Windows phase 计划与共享合约锁定；真机验证在 Windows 宿主机进行，标注 UNVERIFIED 的环节不宣称达成。
- [M3 供应链与可重构建](design/m3-supply-chain.md)：pinned inputs + guest SBOM + release 签名；manifest 连同 sbom 一起掌握，verify-sbom 本地复核 fail-closed。
- [M4 fuzz 与 parser 强化](design/m4-fuzz-hardening.md)：ControlFrame/JSON/OCI/guest C 解析面的 ASAN+UBSAN 与 corpus 回归。
- [M5 Release 签名链](design/m5-release-signing-chain.md)：release-keys.json + key rotation/revocation，revoked 立即拒收。
- [M6 CI pipeline](design/m6-ci-pipeline.md)：GitHub Actions：swift test + fuzz + guest build + 负人 regression + evidence。
- [M7 Release 发布渠道骨架](design/m7-release-channel.md)：channel.json + 多 key 声明 + minGuestAssetVersionFloor + publish/verify-channel CLI。
- [M8 CI 发布管道](design/m8-ci-release-pipeline.md)：GitHub Actions 上 tag 触发 M7 发布 pipeline 生成 release assets。
- [M9 发布 bundle](design/m9-release-bundle.md)：guest-bundle-<tag>.tar.gz + checksums.txt + README quick-start。
- [M10 可复构建](design/m10-reproducible-build.md)：SOURCE_DATE_EPOCH 驱动 bit-for-bit 可复构建 + CI 双跑一致性。
- [M11 幂等发布管道](design/m11-idempotent-release.md)：commit+key 固定时 build→sign→publish 输出 byte-identical。
- [M12 沙箱生命周期 CLI](design/m12-sandbox-lifecycle-cli.md)：daemon 模型的 run/ps/exec/stop/rm。
- [M13 macOS GUI](design/m13-gui-macos.md)：SwiftUI + AppKit 的 Docker Desktop 型管理面板。
- [M14 Guest Display](design/m14-guest-display.md)：virtio-gpu spike 实证结论与自定义 kernel 决策点。
- [M14c GUI Display](design/m14c-gui-display.md)：virtio-gpu framebuffer → NSView 串 SwiftUI 窗口。
- [M15 GUI Polish](design/m15-gui-polish.md)：drag-drop workspace / Login Item / terminal interactivity。
- [M16 Docker Parity GUI](design/m16-docker-parity-gui.md)：sandboxes表/restart/consoleLog/manifests面板/sidebar导航。
- [M17 Menubar Polish](design/m17-menubar-polish.md)：菜单栏沙箱动作、@AppStorage 偏好、daemon autostart。
- [M18 Guest 内核纵深](design/m18-guest-kernel-hardening.md)：Landlock 路径白名单 + seccomp-bpf deny-list，fail-closed 串联 exec 硬化。
- [M19 安全证据 corpus](design/m19-security-corpora.md)：INV-03/04/05/06 四套 corpus + 证据 JSON + CI job。
- [M78 确认对话框的闸](design/m78-confirmation-gate.md)：确认对话框的「确认」此前可能被程序性地误触发；现在按对话框标识并要求对话框至少出现 0.4 秒。
- [M77 broker 的端口与 userinfo](design/m77-broker-ports-and-userinfo.md)：allowlist 此前不限端口；带用户名 / 密码的 URL 现在被拒绝。
- [M76 resume 之后的 console](design/m76-console-survives-resume.md)：此前 resume 之后 Console 不再更新；改用串口形式的 console 设备。
- [M75 guest 驱动的宿主状态加上限](design/m75-bound-guest-driven-host-state.md)：不停发帧的 guest（或者只是输出很多的终端）此前会让常驻 daemon 的内存无限增长。
- [M74 CI lint 与被掩盖的失败](design/m74-ci-lint-and-hidden-failures.md)：工作流 lint；最近 50 次「成功」的 CI 里 19 次单元测试其实失败过；确认 CI 现在会变红。
- [M73 CI 的测试步骤与 broker 地址判定](design/m73-ci-never-failed-on-tests-and-broker-addresses.md)：CI 的单元测试步骤此前从不会失败（已修）；broker 的环回 / 内网判定按字节；凭据不在明文连接上发送。
- [M72 broker 的跳转](design/m72-broker-redirects.md)：broker 此前自动跟随跳转，allowlist 内的主机可以把请求带到 allowlist 之外（含宿主环回 / 内网）；现在逐跳重新过策略门。
- [M71 OCI 校验与凭据域 ID](design/m71-oci-gid-domain-id-and-core-hardening.md)：OCI 校验补上 gid 与控制字符；凭据域 ID 只接受 ASCII；核心库里一处越界崩溃。
- [M70 grant 的 path 范围与解码校验](design/m70-grant-path-scope-and-validated-decoding.md)：凭据 grant 的 path 前缀按段判定并拒绝歧义路径；解码不再绕过校验。
- [M69 候选重建（含 M68）](design/m69-candidate-rebuilt-with-m68.md)：候选 guest 按当前源码重建，doctor 对它无发现。
- [M68 失败的下载不留痕迹](design/m68-failed-broker-download-leaves-nothing.md)：broker 下载失败时不再留下空文件，也不再清空 inbound 里已有的同名文件。
- [M67 一条断言一条跳过](design/m67-one-skip-per-assertion.md)：锁屏跳过与断言一一对应，「未验证 N 条」数的是断言；自检用 lint 守住。
- [M66 没有执行到的断言](design/m66-silently-unexecuted-assertions.md)：证据文件记录通过了哪些断言，据此找出「没执行、也没记跳过」的检查。
- [M65 验证欠账](design/m65-verification-debt.md)：把历次 E2E 证据连起来读——每条没有被验证的断言上一次被验证是哪个 commit，哪些从未被验证。
- [M64 resume 后不握手的处理](design/m64-resume-without-handshake-marks-failed.md)：沙箱标为 failed 并可 Restart，不再永远停在 resuming（真机路径待解锁后验证）。
- [M63 重建候选 guest](design/m63-candidate-rebuilt-from-current-source.md)：候选按当前源码重建（未安装）；构建脚本的相对路径陷阱已修。
- [M62 强制退出时的 Display 清理](design/m62-forced-quit-cleans-display-session.md)：第 3 级强制退出同样清掉 Display 会话的私盘，不留孤儿 VM。
- [M61 退出兜底的验证](design/m61-quit-fallback-levels-verified.md)：sheet 不响应「收起」广播时 ⌘Q 仍然有效；此前第 2、3 级兜底从未被执行过。
- [M60 两处补验证](design/m60-console-tail-on-real-guest-and-pty-order-test.md)：引导超时报错的 console 结尾有了真机用例；终端关闭 / 打开顺序有了单元测试。
- [M59 全套件满载循环与 console 结尾](design/m59-soak-all-suites-and-console-tail.md)：引导 / 恢复超时报错里的 console 线索此前一直是开头而不是结尾；resume 偶发超时仍未查清。
- [M58 soak 工具与三个偶发失败](design/m58-soak-tool-and-three-more-races.md)：`scripts/e2e-soak.sh` 在 CPU 满载下循环跑套件并保留失败现场；修复「已收到的应答被丢弃」等。
- [M57 suspend 释放 VM 与 LogStore 死锁](design/m57-suspend-releases-vm-and-logstore-deadlock.md)：suspended 的沙箱不再占着 guest 内存；点 Shutdown Daemon 可能让 App 永久卡死的原因查清并修复。
- [M56 偶发失败排查](design/m56-flake-hunt.md)：CPU 满载下循环 GUI 套件；修掉 resume 偶发被拒与两处测试竞争，退出时不再可能执行待确认的操作；还有一个未查清的退出挂起。
- [M55 确认对话框的端到端验证](design/m55-confirmations-end-to-end.md)：Restart / Shutdown Daemon 的确认走真机流程；回车不执行不可撤销的操作，Esc 取消。
- [M54 真实的对话框按钮与 ⌘Q](design/m54-real-dialog-buttons-and-quit.md)：自检点对话框里真实的按钮（不需要辅助功能授权）；确认对话框开着时 ⌘Q 能退出且不执行待确认的操作。
- [M53 不可撤销的操作先确认](design/m53-confirm-destructive-actions.md)：GUI 的 Rm / Restart / Stop / Shutdown Daemon 此前一点即执行。
- [M52 GUI 里的版本偏差与修订号守卫](design/m52-skew-in-gui-and-revision-guard.md)：Stats 面板列出 guest 资产缺什么；旧 daemon 提示有了应用内自检；请求集合钉在修订号上。
- [M51 版本偏差与 doctor](design/m51-version-skew-doctor.md)：`dbx-poc doctor` 报告正在运行的 daemon 与各沙箱的 guest 资产相对当前代码缺哪些修复；GUI 在 daemon 较旧时提示。
- [M50 Manifests 面板与菜单栏弹窗](design/m50-manifests-panel-and-menubar.md)：逻辑移出视图并进入应用内自检；修掉「签名列永远是 -」与「弹窗吞掉错误」。
- [M49 TSan 覆盖面与 accept 循环](design/m49-tsan-coverage-and-accept-loop.md)：TSan 覆盖全部真机套件、GUI 进程与单元测试（0 报告）；一次错误诊断与真正的原因（测试里的重复 close）；监听 socket 失效时 daemon 停止而不是空转。
- [M48 runtime 串行化与 TSan](design/m48-runtime-serialization-and-tsan.md)：`onQueue` 成为访问沙箱状态的唯一入口；`scripts/tsan-e2e.sh` 用 ThreadSanitizer 跑真机套件（0 报告）。
- [M46 故障夹具、描述符继承、runtime 竞争](design/m46-control-loss-fixture-fd-hygiene-runtime-race.md)：workload 的 stdin 曾是控制通道（已修）；`onQueue` 曾不在队列上导致 daemon 崩溃（已修）；控制面丢失有了常驻回归。
- [M45 failed 沙箱与密钥覆盖保护](design/m45-failed-sandbox-and-key-overwrite.md)：控制面丢失后立刻显示 failed 并带原因、Restart 一步重建；`gen-*-key` 不再悄悄覆盖已有私钥。
- [M44 证据里的跳过、终端重绘](design/m44-evidence-skips-terminal-redraw.md)：环境缺失的跳过计为不完整；终端按语义处理 `\r`；其余等待接入控制面丢失。
- [M43 控制面死亡与 broker 结果](design/m43-control-loss-and-broker-result.md)：guest 控制进程死亡时宿主立刻发现；`brokerreq` 的退出码反映真实结果。
- [M42 broker 入口与客户端断开](design/m42-broker-entry-and-client-disconnect.md)：workload 可经 broker socket 杀掉 guest 控制面（已修）；exec 客户端断开后的处理。
- [M41 取消在途的 exec](design/m41-exec-cancel.md)：`exec-cancel`、Ctrl-C、GUI Cancel；按实际结果判定旧 guest 不支持。
- [M39 exec 的输出](design/m39-exec-output.md)：管道死锁、1023 字节静默截断、退出码被改写——修复与对旧 guest 的提示。
- [M38 guest 候选](design/m38-guest-candidate.md)：正式构建的 guest 候选在全量 E2E 上的验证；带备份 / 回滚的安装脚本。
- [M37 workspace 同步的边界](design/m37-workspace-sync-boundary.md)：INV-05 的真机证据；宿主 TOCTOU、guest 接收端跟随符号链接（guest 内提权）及其修复与宿主闸门。
- [M36 E2E 证据化](design/m36-e2e-evidence.md)：`e2e-all.sh` 产出机器可读证据并按安全不变量汇总；安全验证矩阵 §2.1 由证据文件生成。
- [M35 宿主侧状态权限](design/m35-host-state-permissions.md)：沙箱盘、快照、密钥、明文 VM 状态临时文件、日志的权限不再依赖父目录与 umask；daemon socket 对端身份检查。
- [M34 签名/发布类子命令 fail-closed](design/m34-release-cli-fail-closed.md)：拼错的选项不再被静默忽略（曾导致防回滚下限被悄悄放宽、密钥文件被原地覆盖）；私钥文件 0600；no-VM e2e 接入 CI。
- [M33 其余面板与终端生命周期](design/m33-panels-and-pty-lifecycle.md)：终端只能打开一次的根因与修复、终端输出净化、Stats/Console/Workspace 模型化并纳入 GUI flow。
- [M32 GUI 操作全链路](design/m32-gui-operation-flow.md)：按钮逻辑移入视图模型并由自检驱动真实 daemon + VM；Exec 命令行支持引号；引导类请求的客户端超时。
- [M31 sheet 打开时无法退出 / Open Display 崩溃](design/m31-display-cmdq.md)：⌘Q 的主因（AppKit 在有 sheet 时静默拒绝终止）与修复；⌘Q 各条根因的最终状态表。
- [M30 GUI 可自动化验证](design/m30-gui-automation.md)：GUI 隔离启动、应用内自检（菜单 / 合成 ⌘Q / 主线程卡顿）、行内操作按状态启用；含对 ⌘Q 根因的更正。
- [M28 suspend 失败回滚与 GUI 对齐](design/m28-suspend-rollback-and-gui-alignment.md)：suspend 中途失败回滚到 running；GUI 不再删除 daemon socket、原因码可读呈现；含 GUI 手测清单。
- [M27 宿主侧健壮性收尾](design/m27-host-robustness.md)：CLI 参数 fail-closed、daemon 单实例守卫、跨进程 sweep 安全、销毁 suspended 沙箱删快照、锁屏 resume 诊断。
- [M26 引导失败诊断与在途操作取消](design/m26-boot-diagnosis-and-cancel.md)：静默引导看门狗 + 内存估算提示；`rm --force`/`stop`/`shutdown` 打断在途 exec。
- [M25 E2E 隔离化与卫生审计](design/m25-e2e-isolation.md)：`DBX_SUPPORT_ROOT` + 公共 harness + `e2e-all.sh`（运行前后基线比对，残留即失败）。
- [M24 daemon 并发化与优雅停机](design/m24-daemon-concurrency.md)：每沙箱 opQueue + 协议决策表 + draining 停机；修复 sweep 误删活沙箱（脏 errno）与域标记泄漏。
- [M23 多凭据域隔离](design/m23-credential-domains.md)：凭据域一等化 + COW/快照/会话/调度四层跨域拒绝（INV-02）。
- [M22 分发与公证](design/m22-distribution-notarization.md)：自包含 `.app` + DMG + hardened runtime + 公证 fail-closed + 更新检查（拒绝回滚）。
- [M20 生命周期持久化](design/m20-lifecycle-persistence.md)：VZ suspend/resume + 快照 AEAD 信封 + 「不复活权限」三道闸。
- [M21 资源统计](design/m21-resource-stats.md)：guest cgroup v2 → daemon `stats` → CLI/GUI Stats 面板（CPU%/内存/PIDs）。
- [后续开发计划（M18 起）](design/next-roadmap.md)：M18 guest 内核纵深 → M19 安全证据 corpus → M21 统计 → M20 快照/不复活 → M22 发布 v0.2.0 → M23 多凭据域（已完成）。
- [平台能力矩阵](design/platform-capability-matrix.md)：列出 VZ 与 Hyper-V 必须在真实目标系统验证的能力和版本冻结产物。
- [工作区同步](design/workspace-sync.md)：定义快照式导入、暂存式导出、冲突、Git 和路径安全语义。
- [安全验证追踪矩阵](security/security-verification-matrix.md)：把十项安全不变量映射到组件、测试、证据和责任角色。

## 开发落地

- [macOS 端开发指导](../macos/README.md)：VZ adapter 范围、前置条件与 POC 顺序。
- [Windows 端开发指导](../windows/README.md)：Hyper-V Gen2 adapter 范围、前置条件与 POC 顺序。
- [开源参考仓库](../references/README.md)：设计文档引用的开源项目本地 clone 到 `references/`，只读对照，不入库。

## 一句话决策

Desk Box 使用 OCI 镜像作为工作负载格式，以独立 Linux VM 作为强隔离边界：Apple Silicon macOS 使用 Apple `Virtualization.framework`，Windows 11 Pro/Enterprise 使用 Hyper-V Generation 2。来宾内运行 `containerd`、`runc` 和固定版本的小型 OpenSandbox `execd` fork；可信宿主 Broker 负责生命周期、工作区同步、出口策略和长期凭据。产品不依赖 Docker Desktop、Kubernetes、WSL2 或宿主 Docker daemon。

## 文档状态

架构方案和 ADR 已作为实现基线接受。安全属性在威胁模型定义的跨平台发布门槛全部通过前，只能称为“按设计满足”，不能称为“已验证安全”。
