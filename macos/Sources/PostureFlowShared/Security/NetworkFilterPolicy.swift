import Foundation

/// Direction of a network flow inspected by `PostureFlowNetExtension` (`NEFilterDataProvider`).
public enum NetworkFlowDirection: String, Codable, Sendable, Equatable {
    case outbound
    case inbound
}

/// Pure-Swift representation of a socket flow evaluated by `NetworkFilterPolicy`.
/// Populated from `NEFilterSocketFlow` + `audit_token_t` inside the System Extension.
public struct NetworkFlowDescriptor: Codable, Sendable, Equatable {
    public let direction: NetworkFlowDirection
    public let remoteHost: String
    public let remotePort: Int
    public let proto: String // "tcp" | "udp"
    public let sourceExecutablePath: String?
    public let sourceSigningID: String?
    public let isSourceSigned: Bool
    public let isApplePlatformBinary: Bool

    public init(
        direction: NetworkFlowDirection,
        remoteHost: String,
        remotePort: Int,
        proto: String = "tcp",
        sourceExecutablePath: String? = nil,
        sourceSigningID: String? = nil,
        isSourceSigned: Bool = true,
        isApplePlatformBinary: Bool = false
    ) {
        self.direction = direction
        self.remoteHost = remoteHost
        self.remotePort = remotePort
        self.proto = proto
        self.sourceExecutablePath = sourceExecutablePath
        self.sourceSigningID = sourceSigningID
        self.isSourceSigned = isSourceSigned
        self.isApplePlatformBinary = isApplePlatformBinary
    }
}

/// Verdict returned by `NetworkFilterPolicy.evaluate(...)`.
public enum NetworkFilterVerdict: Codable, Sendable, Equatable {
    case allow
    case drop(reason: String)

    public var isAllowed: Bool {
        if case .allow = self { return true }
        return false
    }
}

/// Shared App Group policy state synchronized between `PostureFlow.app` and `PostureFlowNetExtension`.
public struct SharedNetworkFilterState: Codable, Sendable, Equatable {
    public var activeMode: PostureMode
    public var blockPlainDNSInTravel: Bool
    public var guardLocalAIPorts: Bool
    public var blockTempDirEgressInTravel: Bool
    public var blockUnsignedEgressInTravel: Bool
    public var blockedThreatIPs: Set<String>
    public var allowedLocalAISigningIDs: Set<String>
    public var updatedAt: Date

    public static let appGroupIdentifier = "group.io.github.mzia.postureflow"
    public static let stateFileName = "netfilter-state.json"

    public static let defaultAllowedLocalAISigningIDs: Set<String> = [
        "io.github.mzia.postureflow",
        "com.apple.Terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "com.microsoft.VSCode",
        "com.todesktop.230313mzl4w4u92", // Cursor
        "com.anthropic.claudefordesktop",
        "com.ollama.ollama"
    ]

    public init(
        activeMode: PostureMode = .work,
        blockPlainDNSInTravel: Bool = true,
        guardLocalAIPorts: Bool = true,
        blockTempDirEgressInTravel: Bool = true,
        blockUnsignedEgressInTravel: Bool = true,
        blockedThreatIPs: Set<String> = [],
        allowedLocalAISigningIDs: Set<String> = Self.defaultAllowedLocalAISigningIDs,
        updatedAt: Date = Date()
    ) {
        self.activeMode = activeMode
        self.blockPlainDNSInTravel = blockPlainDNSInTravel
        self.guardLocalAIPorts = guardLocalAIPorts
        self.blockTempDirEgressInTravel = blockTempDirEgressInTravel
        self.blockUnsignedEgressInTravel = blockUnsignedEgressInTravel
        self.blockedThreatIPs = blockedThreatIPs
        self.allowedLocalAISigningIDs = allowedLocalAISigningIDs
        self.updatedAt = updatedAt
    }

    /// Resolves the shared App Group container file URL (falling back to `~/.config/postureflow` in SwiftPM dev builds).
    public static func resolvedStateURL() -> URL {
        if let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier) {
            return groupURL.appendingPathComponent(stateFileName)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("postureflow", isDirectory: true)
            .appendingPathComponent(stateFileName)
    }

    public func save(to url: URL = resolvedStateURL()) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }

    public static func load(from url: URL = resolvedStateURL()) -> SharedNetworkFilterState {
        guard let data = try? Data(contentsOf: url) else {
            return SharedNetworkFilterState()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(SharedNetworkFilterState.self, from: data)) ?? SharedNetworkFilterState()
    }
}

/// Pure-Swift per-process network filter decision engine shared between `PostureFlowNetExtension` and tests.
public struct NetworkFilterPolicy: Sendable {
    private static let suspiciousStagingPrefixes: [String] = [
        "/tmp/",
        "/private/tmp/",
        "/var/tmp/",
        "/private/var/tmp/",
        "/dev/shm/"
    ]

    /// Browser bundle IDs blocked from talking to localhost AI/MCP ports outside `Dev` mode (anti-DNS-rebinding).
    private static let browserSigningIDs: Set<String> = [
        "com.apple.Safari",
        "com.google.Chrome",
        "org.mozilla.firefox",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser" // Arc
    ]

    public init() {}

    /// Evaluates a socket flow against the active PostureFlow Network Extension policy.
    public static func evaluate(flow: NetworkFlowDescriptor, state: SharedNetworkFilterState) -> NetworkFilterVerdict {
        let host = flow.remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // 1. Always drop flows to/from blocked threat-intelligence or honeypot offender IPs
        if !host.isEmpty && state.blockedThreatIPs.contains(host) {
            return .drop(reason: "Threat/Offender IP blocked: \(host)")
        }

        // 2. Anti-DNS-Leak: drop outbound plaintext port 53 in Travel mode
        if state.activeMode == .travel
            && state.blockPlainDNSInTravel
            && flow.direction == .outbound
            && flow.remotePort == 53 {
            return .drop(reason: "Anti-DNS-Leak: plaintext port 53 blocked in Travel mode")
        }

        // 3. Local AI & MCP Guard: protect loopback AI ports (11434 Ollama, 1234 LM Studio, etc.)
        // from browser DNS-rebinding or unauthorized unsigned processes outside Dev mode
        let isLoopbackDest = (host == "127.0.0.1" || host == "::1" || host == "localhost")
        if state.guardLocalAIPorts
            && state.activeMode != .dev
            && flow.direction == .outbound
            && isLoopbackDest
            && AIPortGuard.knownAIPorts[flow.remotePort] != nil {
            let sigID = flow.sourceSigningID ?? ""
            if browserSigningIDs.contains(sigID) {
                return .drop(reason: "Browser access to local AI/MCP port \(flow.remotePort) blocked outside Dev mode")
            }
            if !flow.isSourceSigned || (!flow.isApplePlatformBinary && !state.allowedLocalAISigningIDs.contains(sigID)) {
                return .drop(reason: "Unapproved process '\(sigID.isEmpty ? "unsigned" : sigID)' blocked from local AI port \(flow.remotePort)")
            }
        }

        // 4. Travel Mode Outbound Egress Hardening (anti-infostealer / anti-C2)
        if state.activeMode == .travel && flow.direction == .outbound && !isLoopbackDest {
            if state.blockTempDirEgressInTravel, let exePath = flow.sourceExecutablePath {
                if suspiciousStagingPrefixes.contains(where: { exePath.hasPrefix($0) })
                    || exePath.contains("/Downloads/") {
                    return .drop(reason: "Travel egress guard: process running from staging/Downloads path blocked (\(exePath))")
                }
            }

            if state.blockUnsignedEgressInTravel && !flow.isSourceSigned && !flow.isApplePlatformBinary {
                return .drop(reason: "Travel egress guard: unsigned binary blocked from outbound network")
            }
        }

        return .allow
    }
}
