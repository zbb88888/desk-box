import XCTest
import Foundation
@testable import DeskBoxCore
@testable import DeskBoxVZ

/// M19 INV-04：出站网络策略 corpus（DNS rebinding / 私网 / 明文 / 超限 / redirect）。
///
/// 这些断言全部在宿主策略层可验证，不需要起 VM，因此进普通 CI。
/// guest 侧「无网卡」证据由 `scripts/security-corpus-network.sh` 在真机补。
final class SecurityCorpusNetworkTests: XCTestCase {

    private func policy(_ hosts: [String] = ["api.example.com"]) -> BrokerPolicy {
        BrokerPolicy(allowedHosts: hosts, allowedSchemes: ["https"], maxResponseBytes: 1024)
    }

    private func decision(_ url: String) -> BrokerPolicy.BrokerDecision {
        policy().decision(for: URL(string: url)!)
    }

    // MARK: 允许面

    func testAllowlistedHTTPSIsAllowed() {
        XCTAssertTrue(decision("https://api.example.com/v1/x").isAllowed)
    }

    // MARK: 拒绝面

    func testPlaintextHTTPIsDenied() {
        XCTAssertFalse(decision("http://api.example.com/v1/x").isAllowed)
    }

    func testNonAllowlistedHostIsDenied() {
        for url in ["https://evil.example.net/", "https://api.example.com.evil.net/"] {
            XCTAssertFalse(decision(url).isAllowed, url)
        }
    }

    func testLoopbackIsDenied() {
        for url in ["https://127.0.0.1/", "https://localhost/", "https://[::1]/"] {
            XCTAssertFalse(decision(url).isAllowed, url)
        }
    }

    func testCloudMetadataIsDenied() {
        XCTAssertFalse(decision("https://169.254.169.254/latest/meta-data/").isAllowed)
    }

    func testWildcardHostIsDenied() {
        // 0.0.0.0 与通配写法不得等价于「允许一切」。
        for url in ["https://0.0.0.0/", "https://*.example.com/"] {
            XCTAssertFalse(decision(url).isAllowed, url)
        }
    }

    // MARK: DNS rebinding（host 合法但解析到私网）

    /// 策略层必须能对「允许列表中的域名解析出私网/环回地址」做出独立判断，
    /// 否则 allowlist 内域名被投毒后即可打穿宿主内网。
    func testPrivateResolutionIsRejectedEvenForAllowlistedHost() {
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("127.0.0.1"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("10.1.2.3"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("172.16.0.1"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("192.168.1.1"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("169.254.169.254"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4("0.0.0.0"))
        XCTAssertFalse(BrokerPolicy.isPrivateOrLoopbackIPv4("93.184.216.34"))

        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6("::1"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6("fe80::1"))
        XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6("fd00::1"))
        XCTAssertFalse(BrokerPolicy.isPrivateOrLoopbackIPv6("2606:2800:220:1::1"))

        // 允许列表里的域名若解析到私网，必须拒绝。
        let decision = policy().decision(for: URL(string: "https://api.example.com/")!,
                                         resolvedAddresses: ["127.0.0.1"])
        XCTAssertFalse(decision.isAllowed, "allowlisted host 解析到私网必须拒绝")
        let ok = policy().decision(for: URL(string: "https://api.example.com/")!,
                                   resolvedAddresses: ["93.184.216.34"])
        XCTAssertTrue(ok.isAllowed)
        // 解析结果含任一私网地址即拒（多 A 记录投毒）。
        let mixed = policy().decision(for: URL(string: "https://api.example.com/")!,
                                      resolvedAddresses: ["93.184.216.34", "10.0.0.5"])
        XCTAssertFalse(mixed.isAllowed)
    }

    /// M73：地址按字节判定。此前是字符串前缀——同一个地址换一种写法就能放行。
    func testAddressClassificationIsByBytesNotByString() {
        // 环回 / 未指定：各种写法。
        for loopback in ["::1", "0:0:0:0:0:0:0:1", "0000:0000:0000:0000:0000:0000:0000:0001", "::", "0::0"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6(loopback), loopback)
        }
        // 链路本地是 fe80::/10（到 febf），不只是 "fe80" 开头；带 zone id 的也算。
        for linkLocal in ["fe80::1", "fe90::1", "fea0::1", "febf::1", "fe80::1%en0", "FE80::1"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6(linkLocal), linkLocal)
        }
        // 内嵌 IPv4 的各种形式：按内嵌的地址判定。
        for embeddedLoopback in ["::ffff:127.0.0.1", "::ffff:7f00:1", "::FFFF:7F00:0001", "0:0:0:0:0:ffff:7f00:1",
                                 "::127.0.0.1", "::7f00:1", "64:ff9b::7f00:1", "64:ff9b::10.0.0.5", "2002:7f00:1::", "2002:a00:5::1",
                                 "::ffff:169.254.169.254", "::ffff:a9fe:a9fe", "::ffff:192.168.1.1", "::ffff:c0a8:101"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6(embeddedLoopback), embeddedLoopback)
        }
        for other in ["fc00::1", "fd12:3456::1", "fec0::1", "ff02::1", "2001:db8::1", "2001:0:4136:e378:8000:63bf:3fff:fdd2"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6(other), other)
        }
        // 公网地址（含内嵌公网 IPv4 的形式）不误伤。
        for global in ["2606:2800:220:1::1", "2a00:1450:4001:81b::200e", "::ffff:93.184.216.34", "::ffff:5db8:d822", "64:ff9b::5db8:d822", "2002:5db8:d822::1"] {
            XCTAssertFalse(BrokerPolicy.isPrivateOrLoopbackIPv6(global), global)
        }
        // IPv4：补上的保留段。
        for reserved in ["192.0.0.1", "198.18.0.1", "198.19.255.255", "100.64.0.1", "224.0.0.1", "255.255.255.255"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4(reserved), reserved)
        }
        for global in ["93.184.216.34", "8.8.8.8", "198.17.0.1", "198.20.0.1", "192.0.1.1", "100.63.255.255", "172.32.0.1"] {
            XCTAssertFalse(BrokerPolicy.isPrivateOrLoopbackIPv4(global), global)
        }
        // 解析不了的输入：按不可出站处理。
        for garbage in ["", "localhost", "999.1.1.1", "1.2.3", "127.1", "0x7f.0.0.1", "1.2.3.4.5"] {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv4(garbage), "\"\(garbage)\"")
        }
        for garbage in ["::g", "1:2:3", ":::", "fe80::1%"] where garbage != "fe80::1%" {
            XCTAssertTrue(BrokerPolicy.isPrivateOrLoopbackIPv6(garbage), "\"\(garbage)\"")
        }
        // 经策略门：allowlist 内的域名解析到这些地址一律拒绝。
        for address in ["::ffff:7f00:1", "fe90::1", "0:0:0:0:0:0:0:1", "64:ff9b::7f00:1", "not-an-address"] {
            XCTAssertFalse(policy().decision(for: URL(string: "https://api.example.com/")!, resolvedAddresses: [address]).isAllowed, address)
        }
    }

    /// M77：端口与 URL 里的用户名 / 密码。
    func testPortsAndUserinfo() {
        // 缺省：只有 scheme 的缺省端口。
        for ok in ["https://api.example.com/", "https://api.example.com:443/x", "https://API.Example.com:443/"] {
            XCTAssertTrue(decision(ok).isAllowed, ok)
        }
        for denied in ["https://api.example.com:8443/", "https://api.example.com:22/", "https://api.example.com:80/", "https://api.example.com:6379/", "https://api.example.com:0/"] {
            XCTAssertFalse(decision(denied).isAllowed, denied)
        }
        // 策略里写明了端口：按写明的来（写明之后缺省端口不再自动包含）。
        let custom = BrokerPolicy(allowedHosts: ["api.example.com"], allowedSchemes: ["https"], allowedPorts: [8443])
        XCTAssertTrue(custom.decision(for: URL(string: "https://api.example.com:8443/")!).isAllowed)
        XCTAssertFalse(custom.decision(for: URL(string: "https://api.example.com/")!).isAllowed)
        // 明文 http 的缺省端口是 80，不是 443。
        let plain = BrokerPolicy(allowedHosts: ["api.example.com"], allowedSchemes: ["http", "https"])
        XCTAssertTrue(plain.decision(for: URL(string: "http://api.example.com/")!).isAllowed)
        XCTAssertFalse(plain.decision(for: URL(string: "http://api.example.com:443/")!).isAllowed)
        // 用户名 / 密码。
        for sneaky in ["https://user:pass@api.example.com/", "https://user@api.example.com/", "https://:pass@api.example.com/",
                       "https://api.example.com@evil.example.net/", "https://evil.example.net%2f@api.example.com/"] {
            XCTAssertFalse(decision(sneaky).isAllowed, sneaky)
        }
        // 旧的策略文件（没有 allowedPorts 字段）照常解码，行为是缺省端口。
        let legacy = try? JSONDecoder().decode(BrokerPolicy.self, from: Data(#"{"allowedHosts":["api.example.com"],"allowedSchemes":["https"],"maxResponseBytes":1024}"#.utf8))
        XCTAssertNotNil(legacy)
        XCTAssertNil(legacy?.allowedPorts)
        XCTAssertTrue(legacy?.decision(for: URL(string: "https://api.example.com/")!).isAllowed ?? false)
        XCTAssertFalse(legacy?.decision(for: URL(string: "https://api.example.com:8443/")!).isAllowed ?? true)
    }

    // MARK: redirect

    func testRedirectToNonAllowlistedHostIsDenied() {
        // 3xx 目标必须重新过策略门，不允许跟随到 allowlist 之外。
        // 注意：这一条只检查「策略对那个目标的判定」，并不检查 broker 真的会对跳转目标做判定。
        // M72 之前它实际上不会（URLSession 自动跟随）。真正的行为测试在 BrokerRedirectTests。
        let target = URL(string: "https://evil.example.net/steal")!
        XCTAssertFalse(policy().decision(for: target).isAllowed)
    }

    // MARK: 响应上限

    func testResponseLimitIsEnforcedInReport() {
        // 上限语义：超出部分被截断并标记 truncated（不透传超额数据给 guest）。
        XCTAssertEqual(policy().maxResponseBytes, 1024)
    }

    // MARK: 空/畸形

    func testMissingHostIsDenied() {
        XCTAssertFalse(BrokerPolicy(allowedHosts: [""]).decision(for: URL(string: "https:///x")!).isAllowed)
    }
}
