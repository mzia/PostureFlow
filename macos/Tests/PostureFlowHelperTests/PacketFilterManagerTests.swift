import XCTest
@testable import PostureFlowShared
@testable import PostureFlowHelper

final class PacketFilterManagerTests: XCTestCase {
    let pfManager = PacketFilterManager()

    func testTravelRulesIncludeStealthMode() {
        let rules = pfManager.generateRules(for: .travel)
        let joined = rules.joined(separator: "\n")

        // Must use valid anchor-scoped loopback and BSD utun group syntax
        XCTAssertFalse(joined.contains("set skip on lo0"))
        XCTAssertTrue(joined.contains("pass quick on lo0 all"))
        XCTAssertTrue(joined.contains("pass in quick on utun all"))
        // Must declare persistent offenders & threat tables
        XCTAssertTrue(joined.contains("table <blocked_offenders> persist"))
        XCTAssertTrue(joined.contains("table <threat_ips> persist"))
        XCTAssertTrue(joined.contains("block drop out quick to <threat_ips>"))
        // Must guard local AI ports from non-loopback traffic
        XCTAssertTrue(joined.contains("block drop in quick on ! lo0 proto tcp to any port { 11434 1234 7860 8888 }"))
        // Must drop ICMP
        XCTAssertTrue(joined.contains("block in quick proto icmp all"))
        XCTAssertTrue(joined.contains("block in quick proto ipv6-icmp all"))
        // Must block in log all
        XCTAssertTrue(joined.contains("block in log all"))
        // Must drop unencrypted DNS port 53 (Anti-DNS-Leak)
        XCTAssertTrue(joined.contains("block out quick proto { tcp, udp } to any port 53"))
    }

    func testDevRulesPermitDevPorts() {
        let devPorts = [3000, 5173, 8080]
        let rules = pfManager.generateRules(for: .dev, devPorts: devPorts)
        let joined = rules.joined(separator: "\n")

        XCTAssertTrue(joined.contains("pass in quick proto tcp to any port { 3000 5173 8080 } keep state"))
        XCTAssertTrue(joined.contains("pass in quick on utun all"))
    }

    func testWorkRulesBlockDevPortsFromLAN() {
        let devPorts = [3000, 8080]
        let rules = pfManager.generateRules(for: .work, devPorts: devPorts)
        let joined = rules.joined(separator: "\n")

        XCTAssertTrue(joined.contains("block in quick proto tcp to any port { 3000 8080 }"))
        XCTAssertTrue(joined.contains("pass in quick proto tcp to any port 631")) // CUPS printing
        XCTAssertTrue(joined.contains("pass in quick on utun all"))
    }

    func testHomeRulesPermitBonjourAndAirDrop() {
        let rules = pfManager.generateRules(for: .home)
        let joined = rules.joined(separator: "\n")

        XCTAssertTrue(joined.contains("pass in quick proto udp to any port 5353")) // mDNS
        XCTAssertTrue(joined.contains("pass in quick proto udp to any port 27031:27040")) // Steam
        XCTAssertTrue(joined.contains("block in log all")) // Block WAN inbound
    }

    func testEmptyDevPortsDoNotEmitInvalidSyntax() {
        let workJoined = pfManager.generateRules(for: .work, devPorts: []).joined(separator: "\n")
        let devJoined = pfManager.generateRules(for: .dev, devPorts: []).joined(separator: "\n")

        XCTAssertFalse(workJoined.contains("port {  }"))
        XCTAssertFalse(devJoined.contains("port {  }"))
    }

    func testOffenderIPValidationRejectsInjectionAndLoopback() {
        XCTAssertEqual(pfManager.validateOffenderIP("192.168.1.50"), "192.168.1.50")
        XCTAssertEqual(pfManager.validateOffenderIP("2001:db8::1"), "2001:db8::1")

        // Loopback, unspecified, multicast, and rule injection must be rejected
        XCTAssertNil(pfManager.validateOffenderIP("127.0.0.1"))
        XCTAssertNil(pfManager.validateOffenderIP("127.0.0.2"))
        XCTAssertNil(pfManager.validateOffenderIP("::1"))
        XCTAssertNil(pfManager.validateOffenderIP("::ffff:127.0.0.1"))
        XCTAssertNil(pfManager.validateOffenderIP("0.0.0.0"))
        XCTAssertNil(pfManager.validateOffenderIP("1.2.3.4\npass in quick all"))
        XCTAssertNil(pfManager.validateOffenderIP("any"))
    }
}
