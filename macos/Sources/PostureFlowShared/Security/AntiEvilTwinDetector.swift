import Foundation

/// Result of evaluating current Wi-Fi network against trusted fingerprints
public enum NetworkTrustEvaluation: Sendable, Equatable {
    case trusted(fingerprint: NetworkFingerprint)
    case unregistered(ssid: String, bssid: String?, gatewayMAC: String?)
    case evilTwinDetected(ssid: String, expectedBSSID: String?, actualBSSID: String?, expectedGateway: String?, actualGateway: String?)
    case disconnected
}

/// Detects rogue Wi-Fi access points advertising legitimate SSIDs (Evil Twin attack defense)
public struct AntiEvilTwinDetector: Sendable {
    public init() {}

    /// Normalizes MAC addresses to canonical lowercase 2-digit colon-separated hex (`00:11:22:33:44:55`)
    /// so macOS `arp -an` output (`0:11:22:33:44:55`) matches CoreWLAN / user fingerprints.
    public static func normalizeMAC(_ mac: String?) -> String? {
        guard let raw = mac?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lowered = raw.lowercased().replacingOccurrences(of: "-", with: ":")
        let octets = lowered.split(separator: ":").map { octet -> String in
            octet.count == 1 ? "0\(octet)" : String(octet)
        }
        return octets.count == 6 ? octets.joined(separator: ":") : lowered
    }

    /// Evaluates current Wi-Fi parameters against the configured trusted network registry
    public static func evaluate(
        currentSSID: String?,
        currentBSSID: String?,
        currentGatewayMAC: String?,
        trustedRegistry: [String: NetworkFingerprint]
    ) -> NetworkTrustEvaluation {
        guard let ssid = currentSSID, !ssid.isEmpty else {
            return .disconnected
        }

        // Check if this SSID has a trusted fingerprint recorded
        guard let expected = trustedRegistry[ssid] else {
            return .unregistered(ssid: ssid, bssid: currentBSSID, gatewayMAC: currentGatewayMAC)
        }

        var isMismatched = false
        var bssidMismatch = false
        var gatewayMismatch = false

        let normCurrentBSSID = normalizeMAC(currentBSSID)
        let normExpectedBSSID = normalizeMAC(expected.bssid)

        let normCurrentGW = normalizeMAC(currentGatewayMAC)
        let normExpectedGW = normalizeMAC(expected.gatewayMAC)

        if let expB = normExpectedBSSID, !expB.isEmpty,
           let curB = normCurrentBSSID, !curB.isEmpty,
           expB != curB {
            isMismatched = true
            bssidMismatch = true
        }

        if let expGW = normExpectedGW, !expGW.isEmpty,
           let curGW = normCurrentGW, !curGW.isEmpty,
           expGW != curGW {
            isMismatched = true
            gatewayMismatch = true
        }

        if isMismatched {
            return .evilTwinDetected(
                ssid: ssid,
                expectedBSSID: bssidMismatch ? expected.bssid : nil,
                actualBSSID: bssidMismatch ? currentBSSID : nil,
                expectedGateway: gatewayMismatch ? expected.gatewayMAC : nil,
                actualGateway: gatewayMismatch ? currentGatewayMAC : nil
            )
        }

        return .trusted(fingerprint: expected)
    }

    /// Resolves the default IPv4 gateway IP via `route -n get default`.
    private static func resolveDefaultGatewayIP() -> String? {
        let res = ProcessRunner.run("/sbin/route", arguments: ["-n", "get", "default"])
        guard res.success else { return nil }
        for line in res.stdout.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("gateway:") {
                let ip = trimmed.dropFirst("gateway:".count).trimmingCharacters(in: .whitespaces)
                if !ip.isEmpty {
                    return ip
                }
            }
        }
        return nil
    }

    /// Reads default gateway MAC address from macOS ARP cache (matching the actual default gateway IP)
    public static func resolveGatewayMAC() -> String? {
        let gatewayIP = resolveDefaultGatewayIP()
        let result = ProcessRunner.run("/usr/sbin/arp", arguments: ["-an"])
        guard result.success else { return nil }
        let output = result.stdout

        // Typical format: "? (192.168.1.1) at 0:11:22:33:44:55 on en0 ifscope [ethernet]"
        for line in output.components(separatedBy: "\n") {
            if let gwIP = gatewayIP {
                guard line.contains("(\(gwIP))") else { continue }
            } else {
                guard line.contains("en0") || line.contains("en1") else { continue }
            }
            let parts = line.components(separatedBy: " ")
            if let atIndex = parts.firstIndex(of: "at"), atIndex + 1 < parts.count {
                let mac = parts[atIndex + 1]
                if mac.contains(":") && mac != "(incomplete)" {
                    return normalizeMAC(mac) ?? mac
                }
            }
        }
        return nil
    }
}
