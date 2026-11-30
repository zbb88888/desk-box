# M70：CredentialGrant 的 path 范围按段判定；解码也走校验

状态：已完成（核心库 + 单元测试）。屏幕仍然锁定：全量回归不完整（本轮改动不涉及 VM）。
关联 `docs/architecture` §5.3（CredentialGrant）、威胁模型 §6（凭据注入）。

## 1. 怎么找到的

屏幕锁着，我换了个办法找「现在就能验证」的工作：给单元测试跑了一遍覆盖率（`swift test --enable-code-coverage`），看核心库里哪些逻辑没有被测到。`CredentialGrant.swift` 只有 75%——grant 的匹配与解析（`matches` / `GrantResolver`）几乎只有一条「歧义时拒绝」的测试。读那段没被测到的代码，发现两个问题。

## 2. 问题

`CredentialGrant` 决定「这个出站请求可不可以带上这份凭据」，绑定主体、scheme、host、端口、method 和 **path 前缀**。

**(a) path 前缀是纯字符串前缀**（`target.path.hasPrefix(pathPrefix)`）：

- 不在段边界上：`/repos/acme` 的 grant 同样放行 `/repos/acme-evil/…`、`/repos/acmecorp`；
- 不处理点段与编码：`/v1/public/../admin` 字符串上以 `/v1/public` 开头，而对端会把它解析成 `/v1/admin`。`%2e%2e`、`%2f`、反斜杠、重复的斜杠同理——宿主看到的字符串与对端最终访问的路径不是一回事。

凭据是按这个判定注入的：判定放宽一分，凭据就多发给一类请求。

**(b) 解码绕过校验**。构造器会校验并规范化（注释写着「非法 grant 不存在」），但类型是 `Codable`，合成的 `Decodable` 直接给属性赋值。从 JSON 来的 grant 可以是 `pathPrefix: ""`（匹配一切路径）、host 里带 `/`、过期时间早于签发时间。`NetworkTarget` 同理（解码出来的 host 可以是大写的）。

## 3. 做法

- `GrantPathPolicy.canonicalPath`：去掉 query / fragment；必须以 `/` 开头；含有控制字符、反斜杠、`%2e` / `%2f` / `%5c` / `%00` / `%25`、空段（重复斜杠）或点段的一律返回 nil——**按歧义拒绝，不尝试替对端解析**。
- `GrantPathPolicy.isWithin`：完全相同，或在段边界上以前缀开头（前缀结尾的斜杠不影响）。
- `matches` 先规范化目标路径（失败即拒绝），再按段判定。
- grant 的 `pathPrefix` 本身也必须是 canonical 的（带点段 / 重复斜杠 / query 的前缀在构造时就被拒绝）。
- `CredentialGrant` 与 `NetworkTarget` 的 `init(from:)` 改为经过各自的校验 / 规范化构造器。

## 4. 验证

`GrantHardeningTests`（8 条用例；`swift test` 488 全绿）：

- 段边界：`/repos/acme`、`/repos/acme/…`（含带 query / fragment 的）放行；`/repos/acme-evil/…`、`/repos/acmecorp`、`/repos/acme.private/x` 等拒绝；
- 13 种歧义路径全部拒绝（`..`、`./..`、大小写的 `%2e%2e`、`%2f`、`%5c`、反斜杠、`//`、`%00`、双重编码 `%252e`、控制字符、不以 `/` 开头）；名字里带点或带普通编码字符的正常路径（`file.tar.gz`、`..hidden`、`caf%C3%A9`）放行；
- 此前没有测试的其它绑定维度：method、端口（含缺省端口）、host（含大小写与结尾的点）、scheme、主体、过期、尚未生效、method 通配；`GrantResolver` 的各种结果；
- 解码：合法 grant 往返不变；5 种非法 grant 解码失败（此前全部成功）；解码同样做规范化。

变异检查（均被杀死并已还原）：把段判定改回 `hasPrefix`；去掉目标路径的规范化。

核心库的行覆盖率：`CredentialGrant.swift` 75% → 接近全覆盖（本轮没有重新出报告，见 §5）。

## 5. 诚实边界

- **这段代码目前没有被任何运行中的路径调用。** `GrantResolver` 是凭据注入的核心契约，但现在的 broker 只做目标级的 allowlist，不注入凭据——所以这不是一个「正在被利用」的缺陷，而是在它被接上之前修掉的。
- 「按歧义拒绝」是保守的：个别合法但少见的路径（比如确实带 `//` 或 `%2F` 的 API）会被拒绝。接上 broker 时如果有这样的目标，需要单独放行，而不是放宽这里。
- 没有处理的：Unicode 规范化不同形式的等价路径、对端对大小写不敏感的路径（`/Repos/ACME`）。范围判定是按字节精确比较的，对这两类只会偏严（拒绝），不会偏松。
- 两条「范围有包含关系」的 grant（`/v1` 与 `/v1/models`）同时匹配时仍按歧义拒绝——这是原有行为，没有改。
- 覆盖率报告只包含核心库（`DeskBoxCore`，1291 行，82%）；daemon、运行时、GUI 不在这份报告里。其余没有被测到的核心库代码（`Audit.swift` 0%、`WorkloadSpec.swift` 74%、`CredentialDomain.swift` 83% 等）这一轮没有看。
- 全量回归第十二轮是锁屏下的不完整结果。
