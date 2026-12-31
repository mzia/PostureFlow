import XCTest
import Darwin
@testable import PostureFlowShared

final class NativeSecurityEnginesTests: XCTestCase {

    // MARK: - AIPortGuard Tests

    func testBindAddressClassification() {
        XCTAssertEqual(AIPortGuard.classifyBindAddress("127.0.0.1"), .loopbackOnly)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("::1"), .loopbackOnly)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("[::1]"), .loopbackOnly)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("0.0.0.0"), .exposedAllInterfaces)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("*"), .exposedAllInterfaces)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("::"), .exposedAllInterfaces)
        XCTAssertEqual(AIPortGuard.classifyBindAddress("192.168.1.10"), .specificInterface)
    }

    func testLsofParsingIdentifiesExposedAIServices() {
        let sample = """
        COMMAND   PID USER   FD   TYPE             DEVICE SIZE/OFF NODE NAME
        ollama   4120 mzia    3u  IPv4 0x1234567890abcdef      0t0  TCP *:11434 (LISTEN)
        ollama   4121 mzia    4u  IPv4 0x1234567890abcde0      0t0  TCP 127.0.0.1:1234 (LISTEN)
        python3  4122 mzia    5u  IPv6 0x1234567890abcde1      0t0  TCP [::]:8888 (LISTEN)
        """
        let sockets = AIPortGuard.parseLsofOutput(sample)
        let report = AIPortGuardAuditHelper.build(sockets)

        XCTAssertEqual(report.sockets.count, 3)
        XCTAssertEqual(report.exposedAIServices.count, 2, "Ollama *:11434 and Jupyter [::]:8888 must be flagged as exposed AI services")
        XCTAssertEqual(report.exposedNonLoopbackCount, 2)
    }

    func testStaticCodeSignatureVerifiesApplePlatformBinary() {
        let sig = AIPortGuard.inspectStaticCodeSignature(atPath: "/bin/ls")
        XCTAssertTrue(sig.isSigned)
        XCTAssertTrue(sig.isValid)
        XCTAssertTrue(sig.isAppleSigned)
    }

    // MARK: - PersistenceAuditor Tests

    func testPersistenceDiffDetectsAddedModifiedAndRemoved() {
        let baseA = PersistenceEntry(category: .userLaunchAgent, path: "/Users/test/Library/LaunchAgents/a.plist", label: "com.a", targetBinary: "/usr/bin/a", isSigned: true, fileSizeBytes: 100)
        let baseB = PersistenceEntry(category: .shellProfile, path: "/Users/test/.zshrc", label: ".zshrc", isSigned: true, fileSizeBytes: 250)

        let currBModified = PersistenceEntry(category: .shellProfile, path: "/Users/test/.zshrc", label: ".zshrc", isSigned: true, fileSizeBytes: 420)
        let currCAdded = PersistenceEntry(category: .userLaunchAgent, path: "/Users/test/Library/LaunchAgents/evil.plist", label: "com.evil", targetBinary: "/tmp/dropper", isSigned: false, fileSizeBytes: 180)

        let diff = PersistenceAuditor.computeDiff(baseline: [baseA, baseB], current: [currBModified, currCAdded])
        XCTAssertTrue(diff.hasChanges)
        XCTAssertEqual(diff.added.map(\.label), ["com.evil"])
        XCTAssertEqual(diff.modified.map(\.label), [".zshrc"])
        XCTAssertEqual(diff.removed.map(\.label), ["com.a"])
        XCTAssertTrue(currCAdded.isSuspicious)
        XCTAssertFalse(baseA.isSuspicious)
    }

    func testPersistenceBaselineRoundTrip() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let baselineFile = tmpDir.appendingPathComponent("baseline.json")
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let sample = [
            PersistenceEntry(category: .globalLaunchDaemon, path: "/Library/LaunchDaemons/com.postureflow.helper.plist", label: "com.postureflow.helper", targetBinary: "/Library/PrivilegedHelperTools/com.postureflow.helper", isSigned: true, fileSizeBytes: 512)
        ]
        try PersistenceAuditor.saveBaseline(sample, to: baselineFile)
        let loaded = PersistenceAuditor.loadBaseline(from: baselineFile)
        XCTAssertEqual(loaded, sample)
    }

    // MARK: - CredentialCloakEngine Immutable Flag Tests

    func testCredentialCloakSetsAndClearsImmutableFlag() throws {
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let secretFile = tmpDir.appendingPathComponent("credentials")
        try "secret=123".write(to: secretFile, atomically: true, encoding: .utf8)
        defer {
            _ = CredentialCloakEngine.setUserImmutableFlag(at: secretFile.path, enabled: false)
            try? FileManager.default.removeItem(at: tmpDir)
        }

        XCTAssertTrue(CredentialCloakEngine.setFileCloaked(at: secretFile.path, cloak: true, useImmutableFlag: true))
        var stCloaked = stat()
        XCTAssertEqual(stat(secretFile.path, &stCloaked), 0)
        XCTAssertEqual(stCloaked.st_mode & 0o777, 0o000)
        XCTAssertNotEqual(stCloaked.st_flags & UInt32(UF_IMMUTABLE), 0)

        XCTAssertTrue(CredentialCloakEngine.setFileCloaked(at: secretFile.path, cloak: false, restorePermissions: 0o600, useImmutableFlag: true))
        var stUncloaked = stat()
        XCTAssertEqual(stat(secretFile.path, &stUncloaked), 0)
        XCTAssertEqual(stUncloaked.st_mode & 0o777, 0o600)
        XCTAssertEqual(stUncloaked.st_flags & UInt32(UF_IMMUTABLE), 0)
    }

    // MARK: - ClipboardHygiene Tests

    func testClipboardSecretDetection() {
        XCTAssertTrue(ClipboardHygieneMonitor.looksLikeSensitiveSecret("AKIAIOSFODNN7EXAMPLE"))
        XCTAssertTrue(ClipboardHygieneMonitor.looksLikeSensitiveSecret("ghp_1234567890abcdefghijklmnop"))
        XCTAssertTrue(ClipboardHygieneMonitor.looksLikeSensitiveSecret("sk-ant-api03-1234567890abcdef"))
        XCTAssertTrue(ClipboardHygieneMonitor.looksLikeSensitiveSecret("-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----"))

        XCTAssertFalse(ClipboardHygieneMonitor.looksLikeSensitiveSecret("hello world regular clipboard text"))
        XCTAssertFalse(ClipboardHygieneMonitor.looksLikeSensitiveSecret("https://github.com/mzia/PostureFlow"))
    }

    // MARK: - SensorActivityMonitor / SSH / TCC Audit Tests

    func testSSHKeyAuditClassifiesFIDO2AndSoftwareKeys() throws {
        let tmpHome = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let sshDir = tmpHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        try "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5 yubikey\n".write(
            to: sshDir.appendingPathComponent("id_ed25519_sk.pub"), atomically: true, encoding: .utf8
        )
        try "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5 software\n".write(
            to: sshDir.appendingPathComponent("id_ed25519.pub"), atomically: true, encoding: .utf8
        )

        let keys = SensorActivityMonitor.auditSSHKeys(homeDirectory: tmpHome)
        XCTAssertEqual(keys.fido2, ["id_ed25519_sk.pub"])
        XCTAssertEqual(keys.software, ["id_ed25519.pub"])
    }

    func testTCCQueryOutputParser() {
        let sample = """
        kTCCServiceScreenCapture|com.example.recorder|2
        kTCCServiceAccessibility|com.example.helper|2
        """
        let grants = SensorActivityMonitor.parseTCCQueryOutput(sample)
        XCTAssertEqual(grants.count, 2)
        XCTAssertEqual(grants[0].service, "kTCCServiceScreenCapture")
        XCTAssertEqual(grants[0].client, "com.example.recorder")
        XCTAssertTrue(grants[0].allowed)
    }

    // MARK: - NetworkFilterPolicy (NEFilterDataProvider Engine) Tests

    func testNetworkFilterBlocksThreatIPsAndPlainDNSInTravel() {
        var state = SharedNetworkFilterState(activeMode: .travel)
        state.blockedThreatIPs.insert("198.51.100.77")

        let threatFlow = NetworkFlowDescriptor(direction: .outbound, remoteHost: "198.51.100.77", remotePort: 443)
        XCTAssertFalse(NetworkFilterPolicy.evaluate(flow: threatFlow, state: state).isAllowed)

        let dnsFlow = NetworkFlowDescriptor(direction: .outbound, remoteHost: "8.8.8.8", remotePort: 53, proto: "udp")
        XCTAssertFalse(NetworkFilterPolicy.evaluate(flow: dnsFlow, state: state).isAllowed)

        state.activeMode = .work
        XCTAssertTrue(NetworkFilterPolicy.evaluate(flow: dnsFlow, state: state).isAllowed)
    }

    func testNetworkFilterGuardsLocalAIPortsFromBrowsersOutsideDev() {
        let workState = SharedNetworkFilterState(activeMode: .work)
        let devState = SharedNetworkFilterState(activeMode: .dev)

        let safariToOllama = NetworkFlowDescriptor(
            direction: .outbound,
            remoteHost: "127.0.0.1",
            remotePort: 11434,
            sourceSigningID: "com.apple.Safari",
            isSourceSigned: true,
            isApplePlatformBinary: true
        )
        let terminalToOllama = NetworkFlowDescriptor(
            direction: .outbound,
            remoteHost: "127.0.0.1",
            remotePort: 11434,
            sourceSigningID: "com.apple.Terminal",
            isSourceSigned: true,
            isApplePlatformBinary: true
        )

        XCTAssertFalse(NetworkFilterPolicy.evaluate(flow: safariToOllama, state: workState).isAllowed)
        XCTAssertTrue(NetworkFilterPolicy.evaluate(flow: terminalToOllama, state: workState).isAllowed)
        XCTAssertTrue(NetworkFilterPolicy.evaluate(flow: safariToOllama, state: devState).isAllowed)
    }

    func testNetworkFilterTravelEgressGuardBlocksTmpAndUnsignedBinaries() {
        let travelState = SharedNetworkFilterState(activeMode: .travel)

        let tmpMalware = NetworkFlowDescriptor(
            direction: .outbound,
            remoteHost: "203.0.113.5",
            remotePort: 443,
            sourceExecutablePath: "/tmp/stealer",
            sourceSigningID: nil,
            isSourceSigned: false
        )
        let downloadsDropper = NetworkFlowDescriptor(
            direction: .outbound,
            remoteHost: "203.0.113.5",
            remotePort: 443,
            sourceExecutablePath: "/Users/mzia/Downloads/installer",
            sourceSigningID: "com.random.app",
            isSourceSigned: true
        )
        let signedApp = NetworkFlowDescriptor(
            direction: .outbound,
            remoteHost: "1.1.1.1",
            remotePort: 443,
            sourceExecutablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
            sourceSigningID: "com.apple.Safari",
            isSourceSigned: true,
            isApplePlatformBinary: true
        )

        XCTAssertFalse(NetworkFilterPolicy.evaluate(flow: tmpMalware, state: travelState).isAllowed)
        XCTAssertFalse(NetworkFilterPolicy.evaluate(flow: downloadsDropper, state: travelState).isAllowed)
        XCTAssertTrue(NetworkFilterPolicy.evaluate(flow: signedApp, state: travelState).isAllowed)
    }
}

private enum AIPortGuardAuditHelper {
    static func build(_ sockets: [ListeningSocketInfo]) -> AIPortAuditReport {
        AIPortAuditReport(sockets: sockets)
    }
}
