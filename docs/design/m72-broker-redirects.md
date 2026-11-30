# M72：broker 不再自动跟随跳转——每一跳都重新过策略门

状态：已完成。**这是一个运行中路径上的安全缺陷**（INV-03 / INV-04）。`BuildRevision.current` 71 → 72。
屏幕仍然锁定：全量回归不完整（本轮改动不涉及 suspend / resume）。
关联 `m2-3-network-credential-broker.md`、`m19`（DNS rebinding 防线、安全语料）、威胁模型 §6-4（「redirect 后的新目标必须重新评估」）。

## 1. 怎么找到的

M70 / M71 的覆盖率报告只包含核心库。这一轮把四个 target 的覆盖率合在一起看：`BrokerService.swift`——宿主上替沙箱发起出站请求的那段代码——单元测试覆盖率 **4%**，只有真机 E2E 走到它。读了一遍。

## 2. 问题

沙箱没有网络接口；出站只能经宿主的 broker，broker 按策略文件里的 allowlist 放行，并在放行前解析域名、拒绝落在环回 / 内网的地址（M19，防 DNS rebinding）。

broker 发请求用的是 `URLSession.shared`：

**(a) 它自动跟随跳转，而策略门只看最初的 URL。** allowlist 里的任何一个主机只要能发出 3xx（自己有开放跳转、被攻陷、或者本来就会跳），请求就会被带到 allowlist 之外的任意地址——包括 `http://127.0.0.1:…`、`169.254.169.254`、内网服务——应答内容照样回给沙箱。allowlist 与 M19 的环回 / 内网防线同时被绕过。

威胁模型里写着「redirect 后的新目标必须重新评估」；安全语料里也有一条名叫 `testRedirectToNonAllowlistedHostIsDenied` 的测试。但那条测试检查的只是「策略对那个目标的判定是拒绝」，**没有检查 broker 会不会对跳转目标做判定**——而它不会。验证矩阵里「redirect」因此被算作已覆盖，是一个虚假的覆盖。

**(b) 凭据按最初的主机注入，跳转之后由 URLSession 决定带不带。** 行为取决于系统版本，不由我们的代码控制。

**(c) 进程级的共享状态。** `URLSession.shared` 带着 cookie 存储、缓存和凭据存储；daemon 是长期运行的，所有沙箱、所有凭据域共用这一个会话。

**(d) 应答先整个读进内存，再按上限截断。** `maxResponseBytes` 限制的是回给沙箱的字节数，不是 daemon 读进内存的字节数——一个很大的应答可以耗尽 daemon 的内存。

## 3. 做法

- broker 自己的 `URLSession`：ephemeral 配置，关闭 cookie、缓存、凭据存储；
- 一个任务代理拒绝所有自动跳转，3xx 应答原样交回；
- `fetch` 自己逐跳处理：取 `Location`（支持相对地址）→ **对新目标走与最初目标完全相同的策略门**（scheme、allowlist、DNS 解析后的环回 / 内网检查）→ 不通过就以 `redirectDenied` 失败，通过才发下一跳；最多 5 跳；3xx 没有可用的 `Location` 即失败；
- 凭据按**每一跳自己的主机**取，上一跳的不会带到下一跳；
- 应答边收边数，达到上限就取消任务；
- 报错与日志里只写跳转两端的主机名，不写 `Location` 的路径和查询串。

## 4. 验证

**单元测试**（`BrokerRedirectTests`，8 条；起一个进程内的真实 HTTP 服务，走真实的 URLSession）：

| 场景 | 结果 |
| --- | --- |
| 跳转到 allowlist 之外的主机 | `redirectDenied`；**那个目标一个请求都没有收到** |
| 跳转到 allowlist 之内、但解析到内网地址的主机 | `redirectDenied`（原因里是那个地址） |
| allowlist 之内的跳转（相对地址、多跳） | 跟随；最终地址正确 |
| 两跳的主机各有 / 只有一个有凭据 | 每一跳只带自己主机的凭据 |
| 跳转成环、没有 `Location`、跳到 `ftp://` | 失败；成环时恰好发出 6 个请求 |
| 30 万字节的应答、上限 1024 | 返回 1024 字节并标记截断；正好等于上限不算截断 |
| 上一个请求设置了 cookie | 之后的请求不带 cookie |

**修复前的行为有对照**（变异体：让 URLSession 自己跟随跳转）：`跟随了跳转，拿到了：internal-secret`——allowlist 之外的那个目标被请求、内容被返回。已还原。

**真机 E2E**（`e2e-broker-exec.sh` B7，3 项；真实网络）：策略里只放行 `google.com`，它对任何请求都 301 到 `www.google.com`。沙箱里 `brokerreq https://google.com/` → 退出码 8，报错说明拒绝跟随跳转到 `www.google.com`；宿主日志有记录；落点上已有的文件没有被动。补丁版夹具与候选 guest 上都通过（25 / 25）。

`swift test` 502 全绿。

## 5. 诚实边界

- **这个缺陷从 broker 存在起（M2-3）就在，而验证矩阵一直把「redirect」记为已覆盖。** 那条语料测试是我没有看穿的虚假覆盖；这一轮在它上面加了说明，矩阵里对应的说法需要以 `BrokerRedirectTests` 为准。
- **你正在运行的 daemon（10 月的构建）有这个缺陷。** 它影响的是「allowlist 里的主机是否可信到不会发出恶意跳转」这个前提。
- (c) 的 cookie 隔离：测试通过了，但把配置改回缺省的变异体**没有**让那条测试失败（对 IP 地址主机，系统本来就不存 cookie）。所以「修复前 cookie 会串」没有被证明，这一条是防御性的。
- (b) 同理：修复前 URLSession 在跨主机跳转时到底带不带 `Authorization`，我没有单独验证；现在的行为由我们的代码决定，并有测试。
- 没有处理的：`Refresh` 头、HTML 里的 meta 跳转（broker 不解析应答内容，不受影响）；HTTP/3 的 Alt-Svc。DNS 解析与实际连接之间仍有时间差（解析一次、连接时系统再解析一次）——M19 就有的局限，这一轮没有改。
- 边收边数是逐字节的异步迭代；上限设得很大（几十 MB）时会慢。
- 全量回归第十四轮是锁屏下的不完整结果；M64 的核心路径仍未在真机上跑过。
