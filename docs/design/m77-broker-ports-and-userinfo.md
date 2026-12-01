# M77：broker 的 allowlist 限定端口；拒绝带用户名 / 密码的 URL

状态：已完成。`BuildRevision.current` 76 → 77。屏幕解锁：全量回归完整。
关联 `m72-broker-redirects.md`、`m73`（§5 里记着「allowlist 没有细化到端口」）。

## 1. 问题

**(a) allowlist 只看主机名。** 策略里放行 `example.com`，沙箱就可以请求 `https://example.com:8443/`、`:6379`、`:22`……同一台主机上别的服务（管理端口、内部 API）都在其中。M72 之后跳转会逐跳过策略门，但「跳到同一个主机的另一个端口」照样通过。

**(b) URL 里的用户名 / 密码。** URL 是沙箱给的。`https://user:pass@example.com/` 能通过策略门（主机名对得上）；网络库可能把它变成一条 `Authorization: Basic …` 头发出去——沙箱借此可以往宿主发出的请求里塞进它自己选的凭据，与 broker 要注入的那一条混在一起。

## 2. 做法

- `BrokerPolicy.allowedPorts`（可选）。策略文件里不写 = 只允许 scheme 的缺省端口（https 443、http 80）；写了就按写明的来。旧的策略文件不需要改，行为从「任意端口」收紧为「缺省端口」。
- 带 `user` 或 `password` 的 URL 一律拒绝。
- 两者都在策略门里，所以最初的目标与每一跳跳转目标同样适用。

## 3. 验证

- 单元测试（`swift test` 511 全绿，新增 2 条）：
  - 缺省只放行 443（https）/ 80（http）；`:8443`、`:22`、`:6379`、`:0` 拒绝；策略写明端口时按写明的来；旧格式的策略文件照常解码；5 种带用户名 / 密码的写法拒绝（含 `host@evil` 这类把 allowlist 里的主机名放在用户名位置的）。
  - 用两个本地 HTTP 服务：跳转到同一主机的另一个端口 → 不跟随，另一个端口上的服务**一个请求都没有收到**；直接请求那个端口同样被拒绝。
  - 变异检查：去掉端口判断 → 测试拿到了另一个端口上的 `admin-panel`。已还原。
- 真机 E2E（`e2e-broker-exec.sh` B8，3 项；不需要网络）：沙箱里 `brokerreq https://example.com:8443/admin` 与 `brokerreq https://someone:secret@example.com/` 都以退出码 8 失败并说明原因；URL 里的密码没有出现在宿主日志里。补丁版夹具与候选 guest 上都是 28 / 28。
- 全量 `e2e-all.sh`：现有 guest 与候选各一遍，见证据文件。

## 4. 诚实边界

- **行为变化**：策略文件没有写 `allowedPorts` 的部署，此前能访问 allowlist 内主机的非缺省端口，现在不能了；需要的话在策略文件里写明。
- (b) 是防御性的：我没有验证修复前网络库是否真的会把 URL 里的用户名 / 密码变成 `Authorization` 头发出去。
- 端口是策略级的（对所有 allowlist 内的主机一视同仁），不是「主机 A 允许 443、主机 B 允许 8443」。
- 仍然没有处理的：域名解析与实际连接之间的时间差（M19 起的既有局限）；broker 没有全局的并发上限与速率限制（M75 §5）。
