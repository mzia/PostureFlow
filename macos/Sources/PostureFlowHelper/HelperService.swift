import Foundation
import Darwin
import Security
import PostureFlowShared

/// Implements the PostureFlowHelperProtocol over Mach XPC.
/// Runs inside the root privileged helper daemon process.
public final class HelperService: NSObject, PostureFlowHelperProtocol, NSXPCListenerDelegate {
    public static let shared = HelperService()

    private let packetFilter = PacketFilterManager.shared
    private let powerManager = PowerManager.shared
    private let stateQueue = DispatchQueue(label: "com.postureflow.helper.state")
    private var currentMode: PostureMode = .work

    private static let persistedStatePath = "/Library/Application Support/PostureFlow/state"

    private static let allowedSigningIdentifiers: Set<String> = [
        "io.github.mzia.postureflow",
        "io.github.mzia.postureflow.cli",
        "io.github.mzia.postureflow.net-extension",
        "io.github.mzia.postureflow.es-extension",
        "io.github.mzia.PostureFlow",
        "com.postureflow.app",
        "com.postureflow.cli",
        "postureflow",
        "PostureFlowApp"
    ]

    public override init() {
        super.init()
    }

    /// Re-applies the last persisted posture anchor automatically on launchd startup so
    /// pfctl protections survive macOS reboots and OS updates without a security gap.
    public func restorePersistedPostureOnBoot() {
        stateQueue.async { [weak self] in
            guard let self = self else { return }
            guard let raw = try? String(contentsOfFile: Self.persistedStatePath, encoding: .utf8) else {
                return
            }
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let savedMode = PostureMode(rawValue: trimmed) else { return }
            let pfResult = self.packetFilter.applyRules(for: savedMode)
            if pfResult.success {
                self.currentMode = savedMode
                NSLog("[PostureFlowHelper] Restored persisted posture '%@' on daemon boot", savedMode.rawValue)
            } else {
                NSLog("[PostureFlowHelper] Warning: failed to restore posture '%@' on boot: %@", savedMode.rawValue, pfResult.error ?? "unknown")
            }
        }
    }

    private func persistActiveMode(_ mode: PostureMode) {
        let url = URL(fileURLWithPath: Self.persistedStatePath)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? mode.rawValue.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - XPC Client Authorization

    /// Verifies that an incoming XPC peer is either root or a legitimate PostureFlow binary.
    private func isAuthorizedClient(_ connection: NSXPCConnection) -> Bool {
        let euid = connection.effectiveUserIdentifier
        let pid = connection.processIdentifier
        guard pid > 0 else { return false }

        // 1. Resolve peer executable path via proc_pidpath
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        guard pathLen > 0 else {
            NSLog("[PostureFlowHelper] Rejected XPC client PID %d: unable to resolve executable path", pid)
            return false
        }
        let exePath = (String(cString: pathBuf) as NSString).resolvingSymlinksInPath

        // Reject world-writable executables or parent directories
        if let attrs = try? FileManager.default.attributesOfItem(atPath: exePath),
           let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue,
           (perms & 0o002) != 0 {
            NSLog("[PostureFlowHelper] Rejected XPC client PID %d: executable is world-writable (%@)", pid, exePath)
            return false
        }

        // 2. Check macOS Code Signing identity via SecCode API
        var secCode: SecCode?
        let guestAttrs: [CFString: Any] = [kSecGuestAttributePid: pid]
        if SecCodeCopyGuestWithAttributes(nil, guestAttrs as CFDictionary, [], &secCode) == errSecSuccess,
           let code = secCode {
            var staticCode: SecStaticCode?
            if SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
               let sCode = staticCode {
                var infoDict: CFDictionary?
                if SecCodeCopySigningInformation(sCode, SecCSFlags(rawValue: kSecCSSigningInformation), &infoDict) == errSecSuccess,
                   let info = infoDict as? [String: Any],
                   let signingID = info[kSecCodeInfoIdentifier as String] as? String,
                   Self.allowedSigningIdentifiers.contains(signingID) {
                    if SecCodeCheckValidity(code, [], nil) == errSecSuccess {
                        return true
                    }
                }
            }
        }

        // 3. Fallback for locally installed (ad-hoc/unsigned) PostureFlow binaries in trusted paths
        let trustedSystemPaths: Set<String> = [
            "/Applications/PostureFlow.app/Contents/MacOS/PostureFlowApp",
            "/usr/local/bin/postureflow"
        ]
        if trustedSystemPaths.contains(exePath) {
            return true
        }

        if euid == 0 && (exePath.hasSuffix("/PostureFlowApp") || exePath.hasSuffix("/postureflow")) {
            return true
        }

        // Allow console user's installed ~/Applications/PostureFlow.app or ~/.local/bin/postureflow
        if let pw = getpwuid(euid), let homeCStr = pw.pointee.pw_dir {
            let userHome = (String(cString: homeCStr) as NSString).resolvingSymlinksInPath
            let trustedUserPaths: Set<String> = [
                "\(userHome)/Applications/PostureFlow.app/Contents/MacOS/PostureFlowApp",
                "\(userHome)/.local/bin/postureflow"
            ]
            if trustedUserPaths.contains(exePath) {
                return true
            }
        }

        NSLog("[PostureFlowHelper] Denied unauthorized XPC connection from PID %d (UID %u, path: %@)", pid, euid, exePath)
        return false
    }

    // MARK: - NSXPCListenerDelegate

    public func listener(_ listener: NSXPCListener, shouldAcceptNewConnection newConnection: NSXPCConnection) -> Bool {
        guard isAuthorizedClient(newConnection) else {
            return false
        }

        let interface = NSXPCInterface(with: PostureFlowHelperProtocol.self)
        newConnection.exportedInterface = interface
        newConnection.exportedObject = self

        newConnection.interruptionHandler = {
            NSLog("[PostureFlowHelper] XPC Connection interrupted")
        }
        newConnection.invalidationHandler = {
            NSLog("[PostureFlowHelper] XPC Connection invalidated")
        }

        newConnection.resume()
        NSLog("[PostureFlowHelper] Accepted authorized XPC client connection (PID: %d)", newConnection.processIdentifier)
        return true
    }

    // MARK: - PostureFlowHelperProtocol Implementation

    public func getVersion(with reply: @escaping (String) -> Void) {
        reply("\(UpdateChecker.appVersion)-macos")
    }

    public func querySystemState(with reply: @escaping (String, Bool, Bool, Bool, String?) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(PostureMode.work.rawValue, false, false, false, "Helper shutting down")
                return
            }
            let isPFActive = self.packetFilter.isAnchorActive()
            let isLowPower = self.powerManager.isLowPowerModeActive()
            let isStealth = (self.currentMode == .travel)
            reply(self.currentMode.rawValue, isPFActive, isLowPower, isStealth, nil)
        }
    }

    public func applyPosture(mode modeString: String, with reply: @escaping (Bool, String?) -> Void) {
        guard let mode = PostureMode(rawValue: modeString) else {
            reply(false, "Invalid posture mode identifier: '\(modeString)'")
            return
        }

        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(false, "Helper shutting down")
                return
            }
            NSLog("[PostureFlowHelper] Applying posture: %@", mode.displayName)

            // 1. Apply Packet Filter Anchor Rules
            let pfResult = self.packetFilter.applyRules(for: mode)
            guard pfResult.success else {
                reply(false, "Firewall error: \(pfResult.error ?? "Unknown")")
                return
            }
            self.currentMode = mode
            self.persistActiveMode(mode)

            // 2. Apply Low Power Mode
            let lowPowerResult = self.powerManager.setLowPowerMode(enabled: mode.enablesLowPowerMode)
            if !lowPowerResult.success {
                NSLog("[PostureFlowHelper] Warning: Failed to set low power mode: %@", lowPowerResult.error ?? "")
            }

            // 3. Apply Display Sleep Timeout
            let displayResult = self.powerManager.setDisplaySleep(minutes: mode.defaultDisplaySleepMinutes)
            if !displayResult.success {
                NSLog("[PostureFlowHelper] Warning: Failed to set display sleep: %@", displayResult.error ?? "")
            }

            reply(true, nil)
        }
    }

    public func applyFirewallRules(rules: [String], anchor: String, with reply: @escaping (Bool, String?) -> Void) {
        // Disallow raw custom pf rule injection over XPC
        reply(false, "Direct raw firewall rule injection is disabled for security.")
    }

    public func setLowPowerMode(enabled: Bool, with reply: @escaping (Bool, String?) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(false, "Helper shutting down")
                return
            }
            let result = self.powerManager.setLowPowerMode(enabled: enabled)
            reply(result.success, result.error)
        }
    }

    public func setDisplaySleep(minutes: Int, with reply: @escaping (Bool, String?) -> Void) {
        guard (1...240).contains(minutes) else {
            reply(false, "Display sleep timeout must be between 1 and 240 minutes")
            return
        }
        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(false, "Helper shutting down")
                return
            }
            let result = self.powerManager.setDisplaySleep(minutes: minutes)
            reply(result.success, result.error)
        }
    }

    public func setBluetoothEnabled(_ enabled: Bool, with reply: @escaping (Bool, String?) -> Void) {
        NSLog("[PostureFlowHelper] setBluetoothEnabled not implemented on macOS helper (requested: %d)", enabled)
        reply(false, "Bluetooth toggling is not implemented in PostureFlowHelper")
    }

    public func restoreFirewallDefaults(with reply: @escaping (Bool, String?) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(false, "Helper shutting down")
                return
            }
            let result = self.packetFilter.flushAnchor()
            _ = self.powerManager.setLowPowerMode(enabled: false)
            _ = self.powerManager.setDisplaySleep(minutes: 15)
            reply(result.success, result.error)
        }
    }

    public func blockOffenderIP(ip: String, with reply: @escaping (Bool, String?) -> Void) {
        stateQueue.async { [weak self] in
            guard let self = self else {
                reply(false, "Helper shutting down")
                return
            }
            NSLog("[PostureFlowHelper] Blocking malicious peer IP: %@", ip)
            let result = self.packetFilter.blockIP(ip)
            reply(result.success, result.error)
        }
    }

    public func emergencyKillSensors(with reply: @escaping (Bool, String?) -> Void) {
        NSLog("[PostureFlowHelper] Engaging emergency sensor privacy kill switch")
        let success = SensorPrivacyController.emergencyKillAllSensors()
        reply(success, success ? nil : "Failed to engage emergency sensor kill switch")
    }

    public func restoreSensors(with reply: @escaping (Bool, String?) -> Void) {
        NSLog("[PostureFlowHelper] Restoring sensor privacy settings")
        let success = SensorPrivacyController.restoreAllSensors()
        reply(success, success ? nil : "Failed to restore sensors")
    }

    public func lockScreen(with reply: @escaping (Bool, String?) -> Void) {
        NSLog("[PostureFlowHelper] Locking macOS desktop session")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["displaysleepnow"]
        do {
            try process.run()
            process.waitUntilExit()
            reply(process.terminationStatus == 0, nil)
        } catch {
            reply(false, error.localizedDescription)
        }
    }
}
