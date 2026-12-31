import Foundation
import Darwin
import Security
import LocalAuthentication

/// Developer secret files eligible for posture-aware cloaking.
public struct SecretCloakTarget: Codable, Sendable, Equatable {
    public let name: String
    public let relativePath: String
    public let defaultPermissions: Int

    public init(name: String, relativePath: String, defaultPermissions: Int = 0o600) {
        self.name = name
        self.relativePath = relativePath
        self.defaultPermissions = defaultPermissions
    }

    public func resolvedURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory.appendingPathComponent(relativePath)
    }
}

/// Status of developer credentials on the host machine
public struct CredentialCloakStatus: Sendable, Codable, Equatable {
    public var isSSHAgentPurged: Bool
    public var isAWSCredentialsCloaked: Bool
    public var isPasswordManagerLocked: Bool
    public var isKeychainLocked: Bool
    public var cloakedFilesCount: Int
    public var lastActionTimestamp: Date?

    public init(
        isSSHAgentPurged: Bool = false,
        isAWSCredentialsCloaked: Bool = false,
        isPasswordManagerLocked: Bool = false,
        isKeychainLocked: Bool = false,
        cloakedFilesCount: Int = 0,
        lastActionTimestamp: Date? = nil
    ) {
        self.isSSHAgentPurged = isSSHAgentPurged
        self.isAWSCredentialsCloaked = isAWSCredentialsCloaked
        self.isPasswordManagerLocked = isPasswordManagerLocked
        self.isKeychainLocked = isKeychainLocked
        self.cloakedFilesCount = cloakedFilesCount
        self.lastActionTimestamp = lastActionTimestamp
    }
}

/// Automatically cloaks developer secrets (with POSIX `000` + BSD `UF_IMMUTABLE`), purges decrypted SSH
/// identities, locks macOS Keychain & vaults, and optionally gates uncloaking with Touch ID (`LAContext`).
public struct CredentialCloakEngine: Sendable {
    public init() {}

    /// AWS Credentials file path (~/.aws/credentials)
    public static var awsCredentialsURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".aws", isDirectory: true)
            .appendingPathComponent("credentials")
    }

    /// Extended developer secret targets commonly harvested by infostealers & rogue AI agents.
    public static let extendedSecretTargets: [SecretCloakTarget] = [
        SecretCloakTarget(name: "Kubernetes Config", relativePath: ".kube/config", defaultPermissions: 0o600),
        SecretCloakTarget(name: "Docker Auth Config", relativePath: ".docker/config.json", defaultPermissions: 0o600),
        SecretCloakTarget(name: "npmrc Token", relativePath: ".npmrc", defaultPermissions: 0o600),
        SecretCloakTarget(name: "PyPI Token", relativePath: ".pypirc", defaultPermissions: 0o600),
        SecretCloakTarget(name: "GitHub CLI Hosts", relativePath: ".config/gh/hosts.yml", defaultPermissions: 0o600)
    ]

    /// Purges all active identities from the ssh-agent memory pool
    @discardableResult
    public static func purgeSSHAgent() -> Bool {
        ProcessRunner.run("/usr/bin/ssh-add", arguments: ["-D"], captureStdout: false).success
    }

    /// Applies or clears BSD `UF_IMMUTABLE` flag and POSIX permissions (`000` vs `restoreMode`) on a secret file.
    @discardableResult
    public static func setFileCloaked(
        at path: String,
        cloak: Bool,
        restorePermissions: Int = 0o600,
        useImmutableFlag: Bool = true
    ) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: path) else {
            return true
        }

        if !cloak && useImmutableFlag {
            // Clear UF_IMMUTABLE first so chmod succeeds
            _ = setUserImmutableFlag(at: path, enabled: false)
        }

        let targetPermissions: NSNumber = NSNumber(value: cloak ? 0o000 : restorePermissions)
        do {
            try fm.setAttributes([.posixPermissions: targetPermissions], ofItemAtPath: path)
        } catch {
            return false
        }

        if cloak && useImmutableFlag {
            _ = setUserImmutableFlag(at: path, enabled: true)
        }

        return true
    }

    /// Sets or clears BSD `UF_IMMUTABLE` (`chflags uchg` / `nouchg`) directly via `Darwin.chflags`.
    @discardableResult
    public static func setUserImmutableFlag(at path: String, enabled: Bool) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        let newFlags: UInt32 = enabled
            ? (st.st_flags | UInt32(UF_IMMUTABLE))
            : (st.st_flags & ~UInt32(UF_IMMUTABLE))
        return chflags(path, newFlags) == 0
    }

    /// Cloaks or restores filesystem permissions on ~/.aws/credentials
    @discardableResult
    public static func setAWSCredentialsCloaked(
        _ cloak: Bool,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        useImmutableFlag: Bool = true
    ) -> Bool {
        let path = homeDirectory
            .appendingPathComponent(".aws", isDirectory: true)
            .appendingPathComponent("credentials")
            .path
        return setFileCloaked(
            at: path,
            cloak: cloak,
            restorePermissions: 0o600,
            useImmutableFlag: useImmutableFlag
        )
    }

    /// Cloaks or restores all present extended developer secret files (`~/.kube/config`, `~/.npmrc`, etc.).
    @discardableResult
    public static func setExtendedSecretsCloaked(
        _ cloak: Bool,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        useImmutableFlag: Bool = true
    ) -> Int {
        var affected = 0
        for target in extendedSecretTargets {
            let path = target.resolvedURL(homeDirectory: homeDirectory).path
            guard FileManager.default.fileExists(atPath: path) else { continue }
            if setFileCloaked(
                at: path,
                cloak: cloak,
                restorePermissions: target.defaultPermissions,
                useImmutableFlag: useImmutableFlag
            ) {
                affected += 1
            }
        }
        return affected
    }

    /// Locks the user's login macOS Keychain via `/usr/bin/security lock-keychain` (zero deprecated C API warnings).
    @discardableResult
    public static func lockUserKeychain() -> Bool {
        ProcessRunner.run("/usr/bin/security", arguments: ["lock-keychain"], captureStdout: false).success
    }

    /// Prompts for Touch ID / Apple Watch / macOS user authentication before uncloaking sensitive credentials.
    public static func authenticateWithTouchID(reason: String = "Authenticate to uncloak developer credentials") async -> Bool {
        let context = LAContext()
        var authError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &authError) else {
            return false
        }
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }

    /// Locks installed CLI password managers (1Password and Bitwarden)
    @discardableResult
    public static func lockPasswordManagers() -> Bool {
        var lockedAny = false

        // Check for 1Password CLI (op)
        let opPaths = ["/usr/local/bin/op", "/opt/homebrew/bin/op"]
        for p in opPaths where FileManager.default.isExecutableFile(atPath: p) {
            if ProcessRunner.run(p, arguments: ["signout"], captureStdout: false).success {
                lockedAny = true
            }
            break
        }

        // Check for Bitwarden CLI (bw)
        let bwPaths = ["/usr/local/bin/bw", "/opt/homebrew/bin/bw"]
        for p in bwPaths where FileManager.default.isExecutableFile(atPath: p) {
            if ProcessRunner.run(p, arguments: ["lock"], captureStdout: false).success {
                lockedAny = true
            }
            break
        }

        return lockedAny
    }

    /// Evaluates posture transition and performs appropriate cloaking/uncloaking
    public static func handlePostureChange(
        from previousMode: PostureMode,
        to newMode: PostureMode,
        config: CredentialCloakConfig,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CredentialCloakStatus {
        guard config.enabled else {
            return CredentialCloakStatus()
        }

        var status = CredentialCloakStatus()
        let awsPath = homeDirectory
            .appendingPathComponent(".aws", isDirectory: true)
            .appendingPathComponent("credentials")
            .path

        // Transitioning away from Dev to Work, Home, or Travel: Cloak!
        if previousMode == .dev && newMode != .dev {
            if config.purgeSSHAgentOnLeaveDev {
                status.isSSHAgentPurged = purgeSSHAgent()
            }
            if config.cloakAWSCredentials {
                status.isAWSCredentialsCloaked = setAWSCredentialsCloaked(
                    true,
                    homeDirectory: homeDirectory,
                    useImmutableFlag: config.applyImmutableFlag
                )
                if status.isAWSCredentialsCloaked && FileManager.default.fileExists(atPath: awsPath) {
                    status.cloakedFilesCount += 1
                }
            }
            if config.cloakExtendedDevSecrets {
                status.cloakedFilesCount += setExtendedSecretsCloaked(
                    true,
                    homeDirectory: homeDirectory,
                    useImmutableFlag: config.applyImmutableFlag
                )
            }
            if config.lockPasswordManagers {
                status.isPasswordManagerLocked = lockPasswordManagers()
            }
            if newMode == .travel && config.lockKeychainOnTravel {
                status.isKeychainLocked = lockUserKeychain()
            }
            status.lastActionTimestamp = Date()
        }

        // Transitioning into Dev mode: Uncloak developer credentials!
        if newMode == .dev {
            if config.cloakAWSCredentials {
                _ = setAWSCredentialsCloaked(
                    false,
                    homeDirectory: homeDirectory,
                    useImmutableFlag: config.applyImmutableFlag
                )
                status.isAWSCredentialsCloaked = false
            }
            if config.cloakExtendedDevSecrets {
                _ = setExtendedSecretsCloaked(
                    false,
                    homeDirectory: homeDirectory,
                    useImmutableFlag: config.applyImmutableFlag
                )
            }
            status.lastActionTimestamp = Date()
        }

        return status
    }
}
