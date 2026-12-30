import Foundation

/// PostureFlow configuration schema for macOS.
public struct PostureConfig: Codable, Sendable {
    public var activeProfile: PostureMode
    public var autoFlowEnabled: Bool
    public var triggersEnabled: Bool
    public var circadianEnabled: Bool
    public var whitelistedSSIDs: [String: PostureMode]
    public var appTriggers: [String: PostureMode]
    public var devPorts: [Int]
    public var hardwareDefense: HardwareDefenseConfig
    public var trustedNetworks: [String: NetworkFingerprint]
    public var credentialCloaking: CredentialCloakConfig
    public var encryptedDNS: EncryptedDNSConfig
    public var globalShortcutsEnabled: Bool

    public init(
        activeProfile: PostureMode = .work,
        autoFlowEnabled: Bool = true,
        triggersEnabled: Bool = true,
        circadianEnabled: Bool = false,
        whitelistedSSIDs: [String: PostureMode] = [:],
        appTriggers: [String: PostureMode] = Self.defaultAppTriggers,
        devPorts: [Int] = [3000, 5173, 8000, 8080],
        hardwareDefense: HardwareDefenseConfig = HardwareDefenseConfig(),
        trustedNetworks: [String: NetworkFingerprint] = [:],
        credentialCloaking: CredentialCloakConfig = CredentialCloakConfig(),
        encryptedDNS: EncryptedDNSConfig = EncryptedDNSConfig(),
        globalShortcutsEnabled: Bool = true
    ) {
        self.activeProfile = activeProfile
        self.autoFlowEnabled = autoFlowEnabled
        self.triggersEnabled = triggersEnabled
        self.circadianEnabled = circadianEnabled
        self.whitelistedSSIDs = whitelistedSSIDs
        self.appTriggers = appTriggers
        self.devPorts = devPorts
        self.hardwareDefense = hardwareDefense
        self.trustedNetworks = trustedNetworks
        self.credentialCloaking = credentialCloaking
        self.encryptedDNS = encryptedDNS
        self.globalShortcutsEnabled = globalShortcutsEnabled
    }

    /// Resilient decoder using `decodeIfPresent` so adding future config keys never wipes saved settings.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.activeProfile = try container.decodeIfPresent(PostureMode.self, forKey: .activeProfile) ?? .work
        self.autoFlowEnabled = try container.decodeIfPresent(Bool.self, forKey: .autoFlowEnabled) ?? true
        self.triggersEnabled = try container.decodeIfPresent(Bool.self, forKey: .triggersEnabled) ?? true
        self.circadianEnabled = try container.decodeIfPresent(Bool.self, forKey: .circadianEnabled) ?? false
        self.whitelistedSSIDs = try container.decodeIfPresent([String: PostureMode].self, forKey: .whitelistedSSIDs) ?? [:]
        self.appTriggers = try container.decodeIfPresent([String: PostureMode].self, forKey: .appTriggers) ?? Self.defaultAppTriggers
        self.devPorts = try container.decodeIfPresent([Int].self, forKey: .devPorts) ?? [3000, 5173, 8000, 8080]
        self.hardwareDefense = try container.decodeIfPresent(HardwareDefenseConfig.self, forKey: .hardwareDefense) ?? HardwareDefenseConfig()
        self.trustedNetworks = try container.decodeIfPresent([String: NetworkFingerprint].self, forKey: .trustedNetworks) ?? [:]
        self.credentialCloaking = try container.decodeIfPresent(CredentialCloakConfig.self, forKey: .credentialCloaking) ?? CredentialCloakConfig()
        self.encryptedDNS = try container.decodeIfPresent(EncryptedDNSConfig.self, forKey: .encryptedDNS) ?? EncryptedDNSConfig()
        self.globalShortcutsEnabled = try container.decodeIfPresent(Bool.self, forKey: .globalShortcutsEnabled) ?? true
    }

    /// Standard macOS bundle identifiers mapped to postures
    public static var defaultAppTriggers: [String: PostureMode] {
        return [
            // Video & Work Collaboration -> Work
            "us.zoom.xos": .work,
            "com.microsoft.teams2": .work,
            "com.tinyspeck.slackmacgap": .work,
            "com.cisco.webexmeetingsapp": .work,
            
            // Developer Tools -> Dev
            "com.apple.dt.Xcode": .dev,
            "com.microsoft.VSCode": .dev,
            "com.sublimetext.4": .dev,
            "com.jetbrains.intellij": .dev,
            "com.mitchellh.ghostty": .dev,
            "com.googlecode.iterm2": .dev,

            // Gaming & Leisure -> Home
            "com.valvesoftware.steam": .home,
            "com.epicgames.EpicGamesLauncher": .home
        ]
    }

    /// Default file system configuration path (~/.config/postureflow/config.json)
    public static var defaultConfigURL: URL {
        let homeDir = FileManager.default.homeDirectoryForCurrentUser
        return homeDir
            .appendingPathComponent(".config", isDirectory: true)
            .appendingPathComponent("postureflow", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    /// Loads configuration from disk, falling back to defaults if not found
    public static func load() -> PostureConfig {
        let url = defaultConfigURL
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let config = try? JSONDecoder().decode(PostureConfig.self, from: data) else {
            return PostureConfig()
        }
        return config
    }

    /// Persists configuration to ~/.config/postureflow/config.json
    public func save() throws {
        let url = Self.defaultConfigURL
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: url, options: .atomic)
    }
}
