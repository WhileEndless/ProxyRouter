import XCTest
@testable import ProxyRouter
import ProxyRouterShared

final class ProxyRouterTests: XCTestCase {

    // MARK: - IPv4 & CIDR Helpers

    func testIPv4ParseAndFormat() {
        let ip = IPv4.parse("198.51.100.42")
        XCTAssertNotNil(ip)
        XCTAssertEqual(IPv4.format(ip!), "198.51.100.42")
        XCTAssertNil(IPv4.parse("999.1.1.1"))
        XCTAssertNil(IPv4.parse("not-an-ip"))
    }

    func testIPv4SubtractAndCIDRs() {
        let baseLo = IPv4.parse("198.51.100.0")!
        let baseHi = IPv4.parse("198.51.100.255")!
        let exLo = IPv4.parse("198.51.100.64")!
        let exHi = IPv4.parse("198.51.100.127")!

        let remaining = IPv4.subtract([(baseLo, baseHi)], [(exLo, exHi)])
        XCTAssertEqual(remaining.count, 2)
        XCTAssertEqual(IPv4.format(remaining[0].0), "198.51.100.0")
        XCTAssertEqual(IPv4.format(remaining[0].1), "198.51.100.63")
        XCTAssertEqual(IPv4.format(remaining[1].0), "198.51.100.128")
        XCTAssertEqual(IPv4.format(remaining[1].1), "198.51.100.255")

        let blocks = remaining.flatMap { IPv4.cidrs($0.0, $0.1) }
        XCTAssertEqual(blocks.map { "\(IPv4.format($0.0))/\($0.1)" }, [
            "198.51.100.0/26",
            "198.51.100.128/25"
        ])
    }

    // MARK: - Target Parsing

    func testTargetSpecParsing() {
        let parsed = TargetSpec.parseList("""
        # comment line
        192.0.2.0/24
        198.51.100.1 - 198.51.100.10
        203.0.113.5
        *.example.com
        api.example.org
        *cdn*.example.net
        *
        bad$$host
        """)

        XCTAssertEqual(parsed.count, 8)
        XCTAssertNil(parsed[0].error)
        XCTAssertNil(parsed[1].error)
        XCTAssertNil(parsed[2].error)
        XCTAssertEqual(parsed[3].spec, .domain("example.com"))
        XCTAssertEqual(parsed[4].spec, .host("api.example.org"))
        XCTAssertEqual(parsed[5].spec, .pattern("*cdn*.example.net"))
        XCTAssertEqual(parsed[6].spec, .any)
        XCTAssertNotNil(parsed[7].error)
    }

    // MARK: - PAC & Evaluator Consistency

    func testEvaluatorTopToBottomPriorityAndExclusions() {
        var p1 = Profile(name: "Primary", isActive: true)
        p1.excludes = "login.example.com"

        var directRule = Rule()
        directRule.name = "Direct API"
        directRule.targets = "api.example.com"
        directRule.action = .direct

        var proxyRule = Rule()
        proxyRule.name = "All example"
        proxyRule.targets = "*.example.com"
        proxyRule.action = .proxy
        proxyRule.proxyKind = .http
        proxyRule.proxyHost = "127.0.0.1"
        proxyRule.proxyPort = 8080

        p1.rules = [directRule, proxyRule]

        var p2 = Profile(name: "Fallback", isActive: true)
        var fallbackRule = Rule()
        fallbackRule.name = "Fallback login"
        fallbackRule.targets = "login.example.com"
        fallbackRule.action = .proxy
        fallbackRule.proxyKind = .socks5
        fallbackRule.proxyHost = "127.0.0.1"
        fallbackRule.proxyPort = 1080
        p2.rules = [fallbackRule]

        // First matching rule wins
        let r1 = Evaluator.evaluate(input: "https://api.example.com/v1", profiles: [p1, p2], dnsLookup: { _ in [] })
        XCTAssertEqual(r1.result, "DIRECT")
        XCTAssertEqual(r1.ruleName, "Direct API")

        // Broader rule matches other subdomains
        let r2 = Evaluator.evaluate(input: "www.example.com", profiles: [p1, p2], dnsLookup: { _ in [] })
        XCTAssertEqual(r2.result, "PROXY 127.0.0.1:8080")
        XCTAssertEqual(r2.ruleName, "All example")

        // Excluded host skips p1 and falls through to p2
        let r3 = Evaluator.evaluate(input: "login.example.com", profiles: [p1, p2], dnsLookup: { _ in [] })
        XCTAssertEqual(r3.result, "SOCKS5 127.0.0.1:1080")
        XCTAssertEqual(r3.profileName, "Fallback")
        XCTAssertEqual(r3.excludedBy.count, 1)

        // PAC does not short-circuit everything with if(true)
        let pac = PACGenerator.generate(profiles: [p1, p2], title: "Wi-Fi")
        XCTAssertTrue(pac.contains("if (host == \"api.example.com\") return \"DIRECT\";"))
        XCTAssertTrue(pac.contains("if (host == \"example.com\" || dnsDomainIs(host, \".example.com\")) return \"PROXY 127.0.0.1:8080\";"))
        XCTAssertFalse(pac.contains("if (true) return"))
    }

    // MARK: - RoutePlanner & Missing Interface Handling

    func testRoutePlannerSkipsMissingAndDownInterfacesSafely() {
        var profile = Profile(name: "Split", isActive: true)

        var missingRule = Rule()
        missingRule.name = "Offline VPN"
        missingRule.targets = "198.51.100.0/24"
        missingRule.action = .direct
        missingRule.outInterface = "utun9"

        var downRule = Rule()
        downRule.name = "Unplugged Ethernet"
        downRule.targets = "203.0.113.0/24"
        downRule.action = .direct
        downRule.outInterface = "en7"

        var activeRule = Rule()
        activeRule.name = "Active VPN"
        activeRule.targets = "192.0.2.0/24"
        activeRule.action = .direct
        activeRule.outInterface = "utun4"

        profile.rules = [missingRule, downRule, activeRule]

        let interfaces: [NetInterface] = [
            NetInterface(name: "en7", addresses: [], isUp: true, isRunning: false, isPointToPoint: false),
            NetInterface(name: "utun4", addresses: ["10.99.0.2"], isUp: true, isRunning: true, isPointToPoint: true)
        ]

        let plan = RoutePlanner.plan([profile], allInterfaces: interfaces, gatewayLookup: { _ in nil })

        // Only the usable utun4 rule produces a route; missing & down interfaces never break the plan
        XCTAssertEqual(plan.routes.count, 1)
        XCTAssertEqual(plan.routes[0], RouteEntry(network: "192.0.2.0", prefix: 24, interface: "utun4", gateway: ""))
        XCTAssertEqual(plan.waitingInterfaces, Set(["utun9", "en7"]))
        XCTAssertEqual(plan.warnings.filter { $0.kind == .waiting }.count, 2)
    }

    func testRoutePlannerFirstMatchingRuleWins() {
        var profile = Profile(name: "Order", isActive: true)

        var r1 = Rule()
        r1.name = "First"
        r1.targets = "192.0.2.0/24"
        r1.action = .direct
        r1.outInterface = "utun4"

        var r2 = Rule()
        r2.name = "Second"
        r2.targets = "192.0.2.0/24"
        r2.action = .direct
        r2.outInterface = "utun5"

        profile.rules = [r1, r2]

        let interfaces = [
            NetInterface(name: "utun4", addresses: ["10.1.0.2"], isUp: true, isRunning: true, isPointToPoint: true),
            NetInterface(name: "utun5", addresses: ["10.2.0.2"], isUp: true, isRunning: true, isPointToPoint: true)
        ]

        let plan = RoutePlanner.plan([profile], allInterfaces: interfaces, gatewayLookup: { _ in nil })
        XCTAssertEqual(plan.routes.count, 1)
        XCTAssertEqual(plan.routes[0].interface, "utun4")
    }

    func testRoutePlannerSkipsNonP2PWithoutGateway() {
        var profile = Profile(name: "LAN", isActive: true)
        var r = Rule()
        r.targets = "192.0.2.0/24"
        r.action = .direct
        r.outInterface = "en0"
        profile.rules = [r]

        let interfaces = [
            NetInterface(name: "en0", addresses: ["192.0.2.50"], isUp: true, isRunning: true, isPointToPoint: false)
        ]

        let plan = RoutePlanner.plan([profile], allInterfaces: interfaces, gatewayLookup: { _ in nil })
        XCTAssertTrue(plan.routes.isEmpty)
        XCTAssertTrue(plan.waitingInterfaces.contains("en0"))
    }

    // MARK: - Helper Protocol Security Validation

    func testHelperValidationRejectsInjectionAndInvalidInputs() {
        XCTAssertTrue(HelperRoute(network: "198.51.100.0", prefix: 24, interface: "utun4", gateway: "").isValid)
        XCTAssertTrue(HelperRoute(network: "198.51.100.1", prefix: 32, interface: "en0", gateway: "192.0.2.1").isValid)

        // Reject shell injection, bad prefix, bad IP
        XCTAssertFalse(HelperRoute(network: "198.51.100.0;rm -rf /", prefix: 24, interface: "utun4", gateway: "").isValid)
        XCTAssertFalse(HelperRoute(network: "198.51.100.0", prefix: 0, interface: "utun4", gateway: "").isValid)
        XCTAssertFalse(HelperRoute(network: "198.51.100.0", prefix: 24, interface: "utun4;id", gateway: "").isValid)
        XCTAssertFalse(HelperRoute(network: "198.51.100.0", prefix: 24, interface: "en0", gateway: "$(id)").isValid)

        // Proxy changes
        XCTAssertTrue(HelperProxyChange(service: "Wi-Fi", url: "http://127.0.0.1:18089/pac/wi-fi.pac?v=1", enabled: true).isValid)
        XCTAssertTrue(HelperProxyChange(service: "Wi-Fi", url: nil, enabled: false).isValid)
        XCTAssertFalse(HelperProxyChange(service: "-setdnsservers", url: nil, enabled: false).isValid)
        XCTAssertFalse(HelperProxyChange(service: "Wi-Fi", url: "file:///etc/passwd", enabled: true).isValid)
        XCTAssertFalse(HelperProxyChange(service: "Wi-Fi", url: "http://127.0.0.1:18089/a b", enabled: true).isValid)
    }

    // MARK: - Backward-Compatible Config Decoding

    func testTolerantDecodingOfOlderConfigWithRemovedFields() throws {
        let json = """
        {
          "version": 1,
          "profiles": [
            {
              "name": "Legacy",
              "isActive": true,
              "rules": [
                {
                  "name": "Old rule",
                  "targets": "198.51.100.0/24",
                  "action": "proxy",
                  "proxyKind": "http",
                  "proxyHost": "127.0.0.1",
                  "proxyPort": 8080,
                  "onlyApps": ["com.example.app"],
                  "outInterface": "utun4"
                }
              ]
            }
          ],
          "settings": {
            "pacPort": 18090,
            "interceptEnabled": true,
            "interceptLAN": true
          }
        }
        """
        let cfg = try JSONDecoder().decode(ConfigFile.self, from: Data(json.utf8))
        XCTAssertEqual(cfg.profiles.count, 1)
        XCTAssertEqual(cfg.profiles[0].rules.count, 1)
        XCTAssertEqual(cfg.profiles[0].rules[0].outInterface, "utun4")
        XCTAssertEqual(cfg.settings.pacPort, 18090)
        XCTAssertEqual(cfg.settings.touchIDGraceMinutes, 5)
        XCTAssertTrue(cfg.settings.autoApplyOnInterfaceChange)
    }
}
