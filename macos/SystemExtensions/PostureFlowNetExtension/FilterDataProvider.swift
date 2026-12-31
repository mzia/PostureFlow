import Foundation
import Darwin
import Security
import NetworkExtension
import PostureFlowShared

/// Native macOS `NEFilterDataProvider` System Extension (`io.github.mzia.postureflow.net-extension`).
/// Evaluates per-process TCP/UDP flows using the shared `NetworkFilterPolicy` engine:
/// - Anti-DNS-Leak (drops plaintext outbound port 53 in Travel mode)
/// - Local AI & MCP Guard (blocks browsers & untrusted processes from `127.0.0.1:11434` / `1234` outside Dev)
/// - Travel Egress Guard (blocks outbound flows from `/tmp`, `~/Downloads`, or unsigned binaries)
/// - Threat & Honeypot Offender IP Blocking
final class FilterDataProvider: NEFilterDataProvider {
    private let stateQueue = DispatchQueue(label: "com.postureflow.netext.state")
    private var filterState: SharedNetworkFilterState = SharedNetworkFilterState.load()
    private var stateFileSource: DispatchSourceFileSystemObject?
    private var stateFileDescriptor: Int32 = -1

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        reloadSharedState()
        startWatchingSharedState()

        // Register broad TCP/UDP socket filter rule so handleNewFlow inspects both loopback AI ports & egress
        let anyRule = NEFilterRule(networkRule: NENetworkRule(
            remoteNetwork: nil,
            remotePrefix: 0,
            localNetwork: nil,
            localPrefix: 0,
            protocol: .any,
            direction: .any
        ), action: .filterData)

        let settings = NEFilterSettings(rules: [anyRule], defaultAction: .allow)
        apply(settings) { error in
            if let error = error {
                NSLog("[PostureFlowNetExtension] Failed to apply filter settings: %@", error.localizedDescription)
            } else {
                NSLog("[PostureFlowNetExtension] Filter started cleanly (mode=%@)", self.filterState.activeMode.rawValue)
            }
            completionHandler(error)
        }
    }

    override func stopFilter(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        stopWatchingSharedState()
        NSLog("[PostureFlowNetExtension] Filter stopped (reason=%d)", reason.rawValue)
        completionHandler()
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        guard let socketFlow = flow as? NEFilterSocketFlow,
              let remoteEndpoint = socketFlow.remoteEndpoint as? NWHostEndpoint else {
            return .allow()
        }

        let remoteHost = remoteEndpoint.hostname
        let remotePort = Int(remoteEndpoint.port) ?? 0
        let proto = (socketFlow.socketProtocol == IPPROTO_UDP) ? "udp" : "tcp"
        let direction: NetworkFlowDirection = (socketFlow.direction == .inbound) ? .inbound : .outbound

        let caller = inspectCaller(auditTokenData: socketFlow.sourceAppAuditToken)
        let descriptor = NetworkFlowDescriptor(
            direction: direction,
            remoteHost: remoteHost,
            remotePort: remotePort,
            proto: proto,
            sourceExecutablePath: caller.executablePath,
            sourceSigningID: caller.signingID,
            isSourceSigned: caller.isSigned,
            isApplePlatformBinary: caller.isAppleSigned
        )

        let currentState = stateQueue.sync { self.filterState }
        let verdict = NetworkFilterPolicy.evaluate(flow: descriptor, state: currentState)

        switch verdict {
        case .allow:
            return .allow()
        case .drop(let reason):
            NSLog("[PostureFlowNetExtension] DROPPED %@ %@:%d (%@) — %@",
                  direction.rawValue, remoteHost, remotePort, caller.signingID ?? caller.executablePath ?? "unknown", reason)
            return .drop()
        }
    }

    // MARK: - Caller Provenance via Audit Token + SecCode

    private func inspectCaller(auditTokenData: Data?) -> (executablePath: String?, signingID: String?, isSigned: Bool, isAppleSigned: Bool) {
        guard let tokenData = auditTokenData, tokenData.count == MemoryLayout<audit_token_t>.size else {
            return (nil, nil, false, false)
        }

        var token = audit_token_t()
        _ = withUnsafeMutableBytes(of: &token) { dst in
            tokenData.copyBytes(to: dst)
        }
        let pid = audit_token_to_pid(token)
        let exePath = AIPortGuard.resolveExecutablePath(pid: pid)

        var guestCode: SecCode?
        let attrs: [CFString: Any] = [kSecGuestAttributeAudit: tokenData as CFData]
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &guestCode) == errSecSuccess,
              let code = guestCode else {
            return (exePath, nil, false, false)
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let sCode = staticCode else {
            return (exePath, nil, false, false)
        }

        var infoDict: CFDictionary?
        guard SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoDict) == errSecSuccess,
              let info = infoDict as? [String: Any] else {
            return (exePath, nil, false, false)
        }

        let signingID = info[kSecCodeInfoIdentifier as String] as? String
        let flags = (info[kSecCodeInfoFlags as String] as? UInt32) ?? 0
        let isAdHoc = (flags & 0x0002) != 0
        let isValid = (SecCodeCheckValidity(code, [], nil) == errSecSuccess)

        var appleReq: SecRequirement?
        var isApple = false
        if SecRequirementCreateWithString("anchor apple" as CFString, [], &appleReq) == errSecSuccess,
           let req = appleReq {
            isApple = (SecCodeCheckValidity(code, [], req) == errSecSuccess)
        }

        return (exePath, signingID, signingID != nil && isValid && !isAdHoc, isApple)
    }

    // MARK: - App Group Policy Watcher

    private func reloadSharedState() {
        let loaded = SharedNetworkFilterState.load()
        stateQueue.async { [weak self] in
            self?.filterState = loaded
        }
    }

    private func startWatchingSharedState() {
        let dirURL = SharedNetworkFilterState.resolvedStateURL().deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        let fd = open(dirURL.path, O_EVTONLY)
        guard fd >= 0 else { return }

        stateFileDescriptor = fd
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .extend, .attrib],
            queue: stateQueue
        )
        source.setEventHandler { [weak self] in
            self?.filterState = SharedNetworkFilterState.load()
        }
        source.setCancelHandler { [weak self] in
            if let fd = self?.stateFileDescriptor, fd >= 0 {
                close(fd)
                self?.stateFileDescriptor = -1
            }
        }
        stateFileSource = source
        source.resume()
    }

    private func stopWatchingSharedState() {
        stateFileSource?.cancel()
        stateFileSource = nil
    }
}
