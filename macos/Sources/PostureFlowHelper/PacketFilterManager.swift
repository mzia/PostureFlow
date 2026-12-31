import Foundation
import Darwin
import PostureFlowShared

/// Manages macOS BSD Packet Filter (`pfctl`) anchors for dynamic firewall rules.
/// Must be executed within the root privileged helper daemon (`PostureFlowHelper`).
public final class PacketFilterManager {
    public static let shared = PacketFilterManager()
    public static let anchorName = "com.postureflow"
    public static let anchorPath = "/etc/pf.anchors/com.postureflow"
    public static let offendersTableName = "blocked_offenders"
    public static let threatTableName = "threat_ips"
    public static let guardedLocalAIPorts: [Int] = [11434, 1234, 7860, 8888]

    private let fileManager = FileManager.default
    private let queue = DispatchQueue(label: "com.postureflow.pfmanager")

    public init() {}

    /// Strictly parses and validates an IPv4/IPv6 offender IP using `inet_pton`/`inet_ntop`.
    /// Rejects malformed strings, pfctl injection attempts, loopback, unspecified, link-local, and multicast addresses.
    public func validateOffenderIP(_ ip: String) -> String? {
        let trimmed = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64 else { return nil }

        // Try IPv4
        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmed, &addr4) == 1 {
            let hostOrder = UInt32(bigEndian: addr4.s_addr)
            let firstOctet = (hostOrder >> 24) & 0xFF
            let secondOctet = (hostOrder >> 16) & 0xFF

            // Reject 0.0.0.0/8, 127.0.0.0/8 (loopback), 169.254.0.0/16 (link-local), 224.0.0.0/4 (multicast), 255.255.255.255
            if firstOctet == 0 || firstOctet == 127 || (firstOctet == 169 && secondOctet == 254)
                || firstOctet >= 224 {
                return nil
            }

            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &addr4, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buf)
        }

        // Try IPv6
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &addr6) == 1 {
            let bytes: [UInt8] = withUnsafeBytes(of: addr6) { Array($0) }
            guard bytes.count == 16 else { return nil }

            let isUnspecified = bytes.allSatisfy { $0 == 0 }
            let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
            let isMulticast = bytes[0] == 0xFF
            let isLinkLocal = bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80
            let isV4Mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xFF && bytes[11] == 0xFF
            let isV4MappedLoopbackOrZero = isV4Mapped && (bytes[12] == 127 || bytes[12] == 0 || bytes[12] >= 224)

            if isUnspecified || isLoopback || isMulticast || isLinkLocal || isV4MappedLoopbackOrZero {
                return nil
            }

            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &addr6, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            return String(cString: buf)
        }

        return nil
    }

    /// Generates valid BSD `pf` anchor rules for the specified posture mode.
    public func generateRules(for mode: PostureMode, devPorts: [Int] = [3000, 5173, 8000, 8080]) -> [String] {
        let validDevPorts = Array(Set(devPorts.filter { (1...65535).contains($0) })).sorted()
        let portList = validDevPorts.map(String.init).joined(separator: " ")

        var rules: [String] = [
            "# PostureFlow macOS Packet Filter Anchor: \(mode.displayName)",
            "# Generated automatically on \(ISO8601DateFormatter().string(from: Date()))",
            ""
        ]

        // 0. Persistent honeypot offender & threat-intelligence tables (updated atomically via pfctl -T)
        rules.append("table <\(Self.offendersTableName)> persist")
        rules.append("table <\(Self.threatTableName)> persist")
        rules.append("block drop in quick from <\(Self.offendersTableName)> to any")
        rules.append("block drop in quick from <\(Self.threatTableName)> to any")
        rules.append("block drop out quick to <\(Self.threatTableName)>")
        rules.append("")

        // 1. Loopback traffic is always permitted (note: 'set skip' is global-only and invalid in anchors)
        rules.append("pass quick on lo0 all")

        // 1b. Local AI & MCP Exposure Guard: drop non-loopback inbound access to local LLM/notebook ports outside Dev mode
        if mode != .dev {
            let aiPortsList = Self.guardedLocalAIPorts.map(String.init).joined(separator: " ")
            rules.append("# Local AI / MCP Guard: block non-loopback inbound traffic to Ollama, LM Studio, Gradio, Jupyter")
            rules.append("block drop in quick on ! lo0 proto tcp to any port { \(aiPortsList) }")
        }

        // 2. Always pass VPN virtual interface group (BSD pf syntax: 'utun' matches utun0, utun1, ...)
        rules.append("# Trust corporate & private VPN tunnels")
        rules.append("pass in quick on utun all")
        rules.append("pass out quick on utun all")
        rules.append("")

        switch mode {
        case .home:
            rules.append("# Home Posture: Allow local LAN, AirDrop/Bonjour, block inbound WAN")
            rules.append("# Allow Bonjour / mDNS & AirDrop")
            rules.append("pass in quick proto udp to any port 5353")
            rules.append("# Allow local subnet traffic")
            rules.append("pass in quick from 192.168.0.0/16 to any keep state")
            rules.append("pass in quick from 10.0.0.0/8 to any keep state")
            rules.append("pass in quick from 172.16.0.0/12 to any keep state")
            rules.append("# Allow Steam Remote Play & local gaming")
            rules.append("pass in quick proto udp to any port 27031:27040")
            rules.append("# Default drop other inbound")
            rules.append("block in log all")
            rules.append("pass out all keep state")

        case .work:
            rules.append("# Work Posture: Isolate development ports from LAN, pass corporate services")
            if !validDevPorts.isEmpty {
                rules.append("# Block dev ports from local LAN")
                rules.append("block in quick proto tcp to any port { \(portList) }")
            }
            rules.append("# Allow local network printing (IPP/CUPS)")
            rules.append("pass in quick proto tcp to any port 631")
            rules.append("block in log all")
            rules.append("pass out all keep state")

        case .dev:
            rules.append("# Dev Posture: Developer servers exposed for local testing and debugging")
            if !validDevPorts.isEmpty {
                rules.append("pass in quick proto tcp to any port { \(portList) } keep state")
                rules.append("pass in quick proto udp to any port { \(portList) } keep state")
            }
            rules.append("pass out all keep state")

        case .travel:
            rules.append("# Travel Posture: Hostile perimeter lockdown")
            rules.append("# Stealth mode: Drop unsolicited ICMP echo requests (pings)")
            rules.append("block in quick proto icmp all")
            rules.append("block in quick proto ipv6-icmp all")
            rules.append("# Block all inbound traffic")
            rules.append("block in log all")
            rules.append("# Anti-DNS-Leak: Drop unencrypted plain-text DNS (port 53)")
            rules.append("block out quick proto { tcp, udp } to any port 53")
            rules.append("# Allow strictly stateful outbound traffic")
            rules.append("pass out all keep state")
        }

        rules.append("")
        return rules
    }

    /// Writes rules to the anchor file and loads them into pfctl
    public func applyRules(for mode: PostureMode, devPorts: [Int] = [3000, 5173, 8000, 8080]) -> (success: Bool, error: String?) {
        queue.sync {
            let rules = generateRules(for: mode, devPorts: devPorts)
            let content = rules.joined(separator: "\n")

            do {
                let anchorURL = URL(fileURLWithPath: Self.anchorPath)
                let parentDir = anchorURL.deletingLastPathComponent()
                if !fileManager.fileExists(atPath: parentDir.path) {
                    try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
                }
                try content.write(to: anchorURL, atomically: true, encoding: .utf8)

                // Ensure pf is enabled: pfctl -e
                _ = executeCommand("/sbin/pfctl", arguments: ["-e"])

                // Load anchor: pfctl -a com.postureflow -f /etc/pf.anchors/com.postureflow
                let loadResult = executeCommand("/sbin/pfctl", arguments: [
                    "-a", Self.anchorName,
                    "-f", Self.anchorPath
                ])

                if loadResult.exitCode == 0 {
                    return (true, nil)
                } else {
                    return (false, "Failed to load pfctl anchor: \(loadResult.output)")
                }
            } catch {
                return (false, "Error writing anchor rules: \(error.localizedDescription)")
            }
        }
    }

    /// Flushes anchor rules and clears PostureFlow packet filter modifications
    public func flushAnchor() -> (success: Bool, error: String?) {
        queue.sync {
            let result = executeCommand("/sbin/pfctl", arguments: [
                "-a", Self.anchorName,
                "-F", "all"
            ])
            if result.exitCode == 0 {
                try? fileManager.removeItem(atPath: Self.anchorPath)
                return (true, nil)
            } else {
                return (false, result.output)
            }
        }
    }

    /// Verifies if pfctl is enabled and our anchor contains active rules
    public func isAnchorActive() -> Bool {
        queue.sync {
            let result = executeCommand("/sbin/pfctl", arguments: [
                "-a", Self.anchorName,
                "-s", "rules"
            ])
            return result.exitCode == 0 && !result.output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    /// Atomically blocks a strictly validated offending IP via the persistent `pf` offender table
    /// instead of interpolating into `/etc/pf.anchors/com.postureflow`.
    public func blockIP(_ ip: String) -> (success: Bool, error: String?) {
        guard let canonicalIP = validateOffenderIP(ip) else {
            return (false, "Invalid or protected IP address rejected")
        }

        return queue.sync {
            let addResult = executeCommand("/sbin/pfctl", arguments: [
                "-a", Self.anchorName,
                "-t", Self.offendersTableName,
                "-T", "add",
                canonicalIP
            ])
            if addResult.exitCode == 0 {
                return (true, nil)
            } else {
                return (false, "Failed to add offender IP to pf table: \(addResult.output)")
            }
        }
    }

    /// Atomically replaces the `<threat_ips>` pf radix table with validated threat-intelligence IPs.
    public func loadThreatIPs(_ rawIPs: [String]) -> (success: Bool, loadedCount: Int, error: String?) {
        let validIPs = Array(Set(rawIPs.compactMap { validateOffenderIP($0) })).sorted()
        return queue.sync {
            guard !validIPs.isEmpty else {
                _ = executeCommand("/sbin/pfctl", arguments: ["-a", Self.anchorName, "-t", Self.threatTableName, "-T", "flush"])
                return (true, 0, nil)
            }
            var args = ["-a", Self.anchorName, "-t", Self.threatTableName, "-T", "replace"]
            args.append(contentsOf: validIPs)
            let result = executeCommand("/sbin/pfctl", arguments: args)
            if result.exitCode == 0 {
                return (true, validIPs.count, nil)
            }
            return (false, 0, "Failed to update threat_ips table: \(result.output)")
        }
    }

    /// Executes a system binary while draining its pipe BEFORE `waitUntilExit()` to avoid deadlocks.
    private func executeCommand(_ binary: String, arguments: [String]) -> (exitCode: Int32, output: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: binary)
        task.arguments = arguments

        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        do {
            try task.run()
        } catch {
            return (-1, error.localizedDescription)
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let output = String(data: data, encoding: .utf8) ?? ""
        return (task.terminationStatus, output)
    }
}
