import Foundation
import Darwin
import PostureFlowShared

/// Synchronous XPC bridge for the macOS CLI (`postureflow`) to talk directly to `com.postureflow.helper`.
private enum CLIHelperBridge {
    private static func withHelper<T>(
        timeoutSeconds: Double = 3.0,
        _ call: @escaping (PostureFlowHelperProtocol, @escaping (Result<T, Error>) -> Void) -> Void
    ) -> Result<T, Error> {
        let conn = NSXPCConnection(machServiceName: PostureFlowIPCConstants.machServiceName)
        conn.remoteObjectInterface = NSXPCInterface(with: PostureFlowHelperProtocol.self)
        conn.resume()
        defer { conn.invalidate() }

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var outcome: Result<T, Error> = .failure(NSError(
            domain: "PostureFlowCLI",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "Timed out connecting to com.postureflow.helper"]
        ))
        var resolved = false

        let finish: (Result<T, Error>) -> Void = { res in
            lock.lock()
            defer { lock.unlock() }
            guard !resolved else { return }
            resolved = true
            outcome = res
            sem.signal()
        }

        guard let proxy = conn.remoteObjectProxyWithErrorHandler({ error in
            finish(.failure(error))
        }) as? PostureFlowHelperProtocol else {
            return .failure(NSError(
                domain: "PostureFlowCLI",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Unable to create XPC proxy for helper"]
            ))
        }

        call(proxy, finish)
        _ = sem.wait(timeout: .now() + timeoutSeconds)
        return outcome
    }

    static func queryState() -> (mode: PostureMode, isFirewallActive: Bool, isLowPower: Bool, isStealth: Bool)? {
        let res: Result<(PostureMode, Bool, Bool, Bool), Error> = withHelper { helper, finish in
            helper.querySystemState { modeStr, isPF, isLowPower, isStealth, err in
                if let err = err {
                    finish(.failure(NSError(domain: "PostureFlowCLI", code: -1, userInfo: [NSLocalizedDescriptionKey: err])))
                } else {
                    finish(.success((PostureMode(rawValue: modeStr) ?? .work, isPF, isLowPower, isStealth)))
                }
            }
        }
        return try? res.get()
    }

    static func applyPosture(_ mode: PostureMode) -> Result<Bool, Error> {
        withHelper { helper, finish in
            helper.applyPosture(mode: mode.rawValue) { success, err in
                if let err = err {
                    finish(.failure(NSError(domain: "PostureFlowCLI", code: -1, userInfo: [NSLocalizedDescriptionKey: err])))
                } else {
                    finish(.success(success))
                }
            }
        }
    }

    static func restoreDefaults() -> Result<Bool, Error> {
        withHelper { helper, finish in
            helper.restoreFirewallDefaults { success, err in
                if let err = err {
                    finish(.failure(NSError(domain: "PostureFlowCLI", code: -1, userInfo: [NSLocalizedDescriptionKey: err])))
                } else {
                    finish(.success(success))
                }
            }
        }
    }
}

/// Checks active macOS network interfaces via `getifaddrs` to detect live `utun*` VPN tunnels.
private func detectActiveVPNInterface() -> Bool {
    var ifaddr: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return false }
    defer { freeifaddrs(ifaddr) }

    var ptr = first
    while true {
        let flags = Int32(ptr.pointee.ifa_flags)
        let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0
        if isUp, let namePtr = ptr.pointee.ifa_name {
            let name = String(cString: namePtr)
            if name.hasPrefix("utun"), let sa = ptr.pointee.ifa_addr {
                let family = sa.pointee.sa_family
                if family == UInt8(AF_INET) || family == UInt8(AF_INET6) {
                    return true
                }
            }
        }
        guard let next = ptr.pointee.ifa_next else { break }
        ptr = next
    }
    return false
}

/// Renders a dynamically sized Unicode box table without ever truncating values.
private func printBox(title: String, rows: [(String, String)]) {
    let keyWidth = max(16, rows.map { $0.0.count }.max() ?? 16)
    let valWidth = max(35, rows.map { $0.1.count }.max() ?? 35)
    let innerWidth = max(title.count + 2, keyWidth + valWidth + 5)

    let top = "┌" + String(repeating: "─", count: innerWidth) + "┐"
    let mid = "├" + String(repeating: "─", count: innerWidth) + "┤"
    let bot = "└" + String(repeating: "─", count: innerWidth) + "┘"

    print(top)
    let titlePad = max(0, innerWidth - title.count - 1)
    print("│ \(title)\(String(repeating: " ", count: titlePad))│")
    print(mid)
    for (k, v) in rows {
        let kPad = String(repeating: " ", count: max(0, keyWidth - k.count))
        let line = " \(k)\(kPad) : \(v)"
        let rPad = String(repeating: " ", count: max(0, innerWidth - line.count))
        print("│\(line)\(rPad)│")
    }
    print(bot)
}

private func printJSON<T: Encodable>(_ value: T) {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

@main
struct PostureFlowCLI {
    static func printUsage() {
        print("""
        PostureFlow for macOS (v\(UpdateChecker.appVersion))
        Dynamic security posture, native kernel defense, and Apple Silicon power orchestrator.

        USAGE:
            postureflow [OPTIONS] [--json]

        POSTURE SWITCHING:
            --home                Apply Home posture (LAN trusted, mDNS/AirDrop open)
            --work                Apply Work posture (LAN dev blocked, VPN trusted, AI ports guarded)
            --dev                 Apply Dev posture (Local developer ports open)
            --travel              Apply Travel posture (Strict lockdown, ICMP/DNS53 dropped, Low Power)
            --restore             Flush pfctl anchor rules and restore default system state

        LIVE TELEMETRY & AUDITS:
            --status              Display live security posture, helper daemon & network state
            --score               Evaluate and display real-time 100-point security posture score
            --ports               Audit listening sockets & Local AI/MCP port exposure (libproc + SecCode)
            --persistence         Audit LaunchAgents, LaunchDaemons, shell RC & /etc/hosts signatures
            --persistence-baseline Save current persistence snapshot as trusted baseline
            --hygiene             Live CoreMediaIO/CoreAudio cam/mic activity, FIDO2 SSH & TCC audit
            --kill-sensors        Emergency Kill Switch: cuts microphone volume to 0% and locks sensors
            --restore-sensors     Restore microphone and media sensors to standard operation
            --sensors-status      Display live microphone and camera privacy state
            --tether-status       Display connected YubiKeys and physical token tethering status
            --honeypot-status     Display decoy honeypot trap ports and recent intrusion incidents
            --dns-status          Display profile-aware encrypted DNS (DoT/DoH) & Anti-Leak state
            --cloak-status        Display developer secrets cloaking state (AWS, kube, npm, gh, SSH)
            --uncloak             Uncloak developer credentials (restores permissions & clears immutable flag)
            --evil-twin-check     Check current Wi-Fi BSSID & Gateway MAC against trusted fingerprints
            --check-update        Check origin/GitHub for cross-machine commits or new releases
            --update              Fast-forward local repository with latest remote commits
            --mcp, mcp            Launch native Model Context Protocol (MCP) server over stdio
            --json                Output machine-readable JSON (supported by status, score, ports, persistence, hygiene)
            --help, -h            Show this help message
        """)
    }

    static func main() {
        let rawArgs = Array(CommandLine.arguments.dropFirst())
        let jsonOutput = rawArgs.contains("--json")
        let args = rawArgs.filter { $0 != "--json" }

        guard let command = args.first else {
            printUsage()
            exit(0)
        }

        let config = PostureConfig.load()

        switch command {
        case "--help", "-h":
            printUsage()
            exit(0)

        case "--status":
            let live = CLIHelperBridge.queryState()
            let activeMode = live?.mode ?? config.activeProfile
            let pfState = live.map { $0.isFirewallActive ? "Active (com.postureflow)" : "Inactive" } ?? "Helper Offline"
            let lowPower = live.map { $0.isLowPower ? "Active" : "Standard" } ?? (activeMode.enablesLowPowerMode ? "Active" : "Standard")
            let vpnActive = detectActiveVPNInterface()
            let portAudit = AIPortGuard.scanListeningSockets()
            let aiExposure = portAudit.exposedAIServices.isEmpty
                ? "Protected (0 exposed)"
                : "WARNING: \(portAudit.exposedAIServices.count) exposed on 0.0.0.0"

            if jsonOutput {
                struct StatusJSON: Encodable {
                    let version: String
                    let activePosture: String
                    let policy: String
                    let firewallState: String
                    let helperConnected: Bool
                    let vpnActive: Bool
                    let autoFlowEnabled: Bool
                    let triggersEnabled: Bool
                    let lowPowerMode: String
                    let displaySleepMinutes: Int
                    let listeningSockets: Int
                    let exposedAIServices: Int
                }
                printJSON(StatusJSON(
                    version: UpdateChecker.appVersion,
                    activePosture: activeMode.rawValue,
                    policy: activeMode.inboundFirewallPolicy,
                    firewallState: pfState,
                    helperConnected: live != nil,
                    vpnActive: vpnActive,
                    autoFlowEnabled: config.autoFlowEnabled,
                    triggersEnabled: config.triggersEnabled,
                    lowPowerMode: lowPower,
                    displaySleepMinutes: activeMode.defaultDisplaySleepMinutes,
                    listeningSockets: portAudit.sockets.count,
                    exposedAIServices: portAudit.exposedAIServices.count
                ))
            } else {
                printBox(title: "PostureFlow macOS Status (v\(UpdateChecker.appVersion))", rows: [
                    ("Active Posture", activeMode.displayName),
                    ("Policy", activeMode.inboundFirewallPolicy),
                    ("Packet Filter", pfState),
                    ("VPN Tunnel", vpnActive ? "Connected (utun*)" : "Not Detected"),
                    ("AI Port Guard", aiExposure),
                    ("Auto-Flow", config.autoFlowEnabled ? "Enabled" : "Disabled"),
                    ("App Triggers", config.triggersEnabled ? "Enabled" : "Disabled"),
                    ("Low Power Mode", lowPower),
                    ("Display Sleep", "\(activeMode.defaultDisplaySleepMinutes) minutes")
                ])
            }

        case "--home", "--work", "--dev", "--travel":
            let modeString = String(command.dropFirst(2))
            guard let targetMode = PostureMode(rawValue: modeString) else {
                print("Error: Unknown posture mode '\(modeString)'")
                exit(1)
            }

            let previousMode = config.activeProfile
            var updated = config
            updated.activeProfile = targetMode
            do {
                try updated.save()
                // Sync shared Network Extension policy state immediately
                var netState = SharedNetworkFilterState.load()
                netState.activeMode = targetMode
                netState.updatedAt = Date()
                try? netState.save()

                // Handle credential cloaking transition
                _ = CredentialCloakEngine.handlePostureChange(
                    from: previousMode,
                    to: targetMode,
                    config: updated.credentialCloaking
                )

                // Apply system-wide pfctl + power policies directly via XPC helper
                switch CLIHelperBridge.applyPosture(targetMode) {
                case .success(true):
                    print("✔ Switched posture to: \(targetMode.displayName) (enforced via com.postureflow.helper)")
                case .success(false):
                    print("✔ Saved posture: \(targetMode.displayName)")
                    print("  ⚠️ Helper returned failure while applying pfctl rules.")
                case .failure(let err):
                    print("✔ Saved posture: \(targetMode.displayName)")
                    print("  ⚠️ Privileged helper unavailable (\(err.localizedDescription)).")
                    print("  Run 'sudo ./install.sh' to install/upgrade com.postureflow.helper for live pfctl enforcement.")
                }
                print("  \(targetMode.postureDescription)")
            } catch {
                print("Error saving posture configuration: \(error.localizedDescription)")
                exit(1)
            }

        case "--score":
            let live = CLIHelperBridge.queryState()
            let activeMode = live?.mode ?? config.activeProfile
            let isFirewallActive = live?.isFirewallActive ?? false
            let isStealth = live?.isStealth ?? (activeMode == .travel)
            let isLowPower = live?.isLowPower ?? activeMode.enablesLowPowerMode
            let isVPNActive = detectActiveVPNInterface()
            let portAudit = AIPortGuard.scanListeningSockets()
            let yubikeys = YubikeyDetector.detectYubikeys()
            let isEmergency = SensorPrivacyController.isEmergencyKillActive()
            let dnsReport = EncryptedDNSManager.evaluateDNSStatus(mode: activeMode, config: config.encryptedDNS)
            let isCloaked = (activeMode != .dev && config.credentialCloaking.enabled)

            let score = PostureScore(
                mode: activeMode,
                isFirewallActive: isFirewallActive,
                isStealthModeActive: isStealth,
                isVPNActive: isVPNActive,
                openPortCount: portAudit.exposedNonLoopbackCount,
                isLowPowerMode: isLowPower,
                isHardwareTetherActive: config.hardwareDefense.yubikey.enabled && !yubikeys.isEmpty,
                isHoneypotActive: config.hardwareDefense.honeypot.enabled,
                isSensorPrivacyActive: isEmergency,
                isProximityLockActive: config.hardwareDefense.proximity.enabled,
                isEvilTwinDetected: false,
                isEncryptedDNSActive: dnsReport.isEncrypted,
                isCredentialCloaked: isCloaked
            )

            if jsonOutput {
                printJSON(score)
            } else {
                print("PostureFlow Security Score: \(score.score)/100 (Grade: \(score.grade))")
                print("Score Breakdown:")
                for (category, points) in score.breakdown.sorted(by: { $0.key < $1.key }) {
                    let sign = points >= 0 ? "+" : ""
                    print("  • \(category): \(sign)\(points)")
                }
                if !portAudit.exposedAIServices.isEmpty {
                    print("\nAI/MCP Exposure Warnings:")
                    for s in portAudit.exposedAIServices {
                        print("  🚨 \(s.aiServiceLabel ?? "AI Service") (\(s.processName), PID \(s.pid)) exposed on \(s.bindAddress):\(s.port)")
                    }
                }
                if !score.recommendations.isEmpty {
                    print("\nRecommendations:")
                    for rec in score.recommendations {
                        print("  ⚠️ \(rec)")
                    }
                }
            }

        case "--ports":
            let report = AIPortGuard.scanListeningSockets()
            if jsonOutput {
                printJSON(report)
            } else {
                printBox(title: "PostureFlow macOS Port & Local AI Exposure Audit (libproc + SecCode)", rows: [
                    ("Listening Sockets", "\(report.sockets.count)"),
                    ("Exposed Non-Loopback", "\(report.exposedNonLoopbackCount)"),
                    ("Exposed AI/MCP Ports", "\(report.exposedAIServices.count)"),
                    ("Unsigned Listeners", "\(report.unsignedListenerCount)")
                ])
                if !report.sockets.isEmpty {
                    print("\nActive TCP Listeners:")
                    for s in report.sockets {
                        let flag = (s.isAIServicePort && s.exposure == .exposedAllInterfaces)
                            ? "🚨 EXPOSED AI"
                            : (s.isAIServicePort ? "🤖 AI (Loopback)" : (s.exposure == .exposedAllInterfaces ? "⚠️ LAN/ALL" : "🔒 Local"))
                        let aiTag = s.aiServiceLabel.map { " [\($0)]" } ?? ""
                        print("  \(flag)  \(s.bindAddress):\(s.port)  \(s.processName) (PID \(s.pid))\(aiTag) — \(s.signature.summary)")
                    }
                }
            }

        case "--persistence":
            let current = PersistenceAuditor.scanAll()
            let baseline = PersistenceAuditor.loadBaseline()
            let diff = baseline.map { PersistenceAuditor.computeDiff(baseline: $0, current: current) }
            let suspicious = current.filter { $0.isSuspicious }

            if jsonOutput {
                struct PersistenceReportJSON: Encodable {
                    let totalEntries: Int
                    let unsignedCount: Int
                    let hasBaseline: Bool
                    let diff: PersistenceDiff?
                    let entries: [PersistenceEntry]
                }
                printJSON(PersistenceReportJSON(
                    totalEntries: current.count,
                    unsignedCount: suspicious.count,
                    hasBaseline: baseline != nil,
                    diff: diff,
                    entries: current
                ))
            } else {
                printBox(title: "PostureFlow macOS Persistence & Autorun Audit", rows: [
                    ("Total Items Audited", "\(current.count)"),
                    ("Unsigned Launch Items", "\(suspicious.count)"),
                    ("Baseline Snapshot", baseline != nil ? "Loaded" : "Not Set (run --persistence-baseline)"),
                    ("Drift Since Baseline", diff.map { $0.hasChanges ? "+\($0.added.count) added, ~\($0.modified.count) modified, -\($0.removed.count) removed" : "Clean (No Drift)" } ?? "N/A")
                ])
                if let d = diff, d.hasChanges {
                    print("\nBaseline Drift Detected:")
                    for item in d.added {
                        print("  + [ADDED]    \(item.category.rawValue): \(item.label) (\(item.targetBinary ?? item.path))")
                    }
                    for item in d.modified {
                        print("  ~ [MODIFIED] \(item.category.rawValue): \(item.label) (\(item.path))")
                    }
                    for item in d.removed {
                        print("  - [REMOVED]  \(item.category.rawValue): \(item.label)")
                    }
                }
                if !suspicious.isEmpty {
                    print("\nUnsigned / Unverified Launch Items:")
                    for item in suspicious.prefix(15) {
                        print("  ⚠️ \(item.label) -> \(item.targetBinary ?? "(missing binary)") [\(item.path)]")
                    }
                }
            }

        case "--persistence-baseline":
            let entries = PersistenceAuditor.scanAll()
            do {
                try PersistenceAuditor.saveBaseline(entries)
                print("✔ Saved macOS persistence baseline (\(entries.count) items) to \(PersistenceAuditor.baselineURL.path)")
            } catch {
                print("Error saving persistence baseline: \(error.localizedDescription)")
                exit(1)
            }

        case "--hygiene":
            let report = SensorActivityMonitor.captureReport()
            if jsonOutput {
                printJSON(report)
            } else {
                printBox(title: "PostureFlow macOS Hardware, FIDO2 & TCC Hygiene", rows: [
                    ("Camera Active (CMIO)", report.isCameraInUse ? "IN USE" : "Idle"),
                    ("Mic Active (CoreAudio)", report.isMicrophoneInUse ? "IN USE" : "Idle"),
                    ("FIDO2 Hardware SSH", report.fido2SSHKeys.isEmpty ? "None detected" : report.fido2SSHKeys.joined(separator: ", ")),
                    ("Software SSH Keys", report.softwareSSHKeys.isEmpty ? "None" : "\(report.softwareSSHKeys.count) (\(report.softwareSSHKeys.joined(separator: ", ")))"),
                    ("Touch ID / FIDO2 sudo", report.touchIDSudoEnabled ? "Enabled" : "Password Only"),
                    ("System TCC Grants", report.tccHighRiskEntries.isEmpty ? "None readable (run with sudo for TCC.db)" : "\(report.tccHighRiskEntries.count) high-risk entries")
                ])
                if !report.tccHighRiskEntries.isEmpty {
                    print("\nHigh-Risk System TCC Grants (ScreenCapture / Accessibility / FullDiskAccess):")
                    for g in report.tccHighRiskEntries {
                        print("  • \(g.service): \(g.client)")
                    }
                }
            }

        case "--kill-sensors":
            let success = SensorPrivacyController.emergencyKillAllSensors()
            if success {
                print("🚨 EMERGENCY KILL SWITCH ENGAGED: Microphone muted (0%) and sensors locked.")
            } else {
                print("⚠️ Partial success engaging sensor kill switch.")
            }

        case "--restore-sensors":
            let success = SensorPrivacyController.restoreAllSensors()
            if success {
                print("✔ Sensors restored to standard active operation.")
            } else {
                print("⚠️ Unable to fully restore sensors.")
            }

        case "--sensors-status":
            let report = SensorPrivacyController.getReport()
            let camActive = SensorActivityMonitor.isAnyCameraActive()
            let micActive = SensorActivityMonitor.isAnyMicrophoneActive()
            printBox(title: "PostureFlow macOS Hardware & Sensor Privacy", rows: [
                ("Microphone Input", report.microphoneMuted ? "MUTED (0%)" : "ACTIVE (\(report.inputVolumePercent)%)"),
                ("Camera Lockout", report.cameraBlocked ? "ENGAGED" : "Standard"),
                ("Location Lockout", report.locationBlocked ? "ENGAGED" : "Standard"),
                ("Emergency Kill", report.emergencyKillActive ? "ACTIVE (RED)" : "INACTIVE"),
                ("Live Camera Stream", camActive ? "ACTIVE" : "Idle"),
                ("Live Mic Stream", micActive ? "ACTIVE" : "Idle")
            ])

        case "--tether-status":
            let keys = YubikeyDetector.detectYubikeys()
            let cfg = config.hardwareDefense.yubikey
            let primaryName = keys.first?.name ?? "None Connected"
            printBox(title: "PostureFlow YubiKey Physical Token Tether", rows: [
                ("Tethering Master", cfg.enabled ? "Enabled" : "Disabled"),
                ("Auto-Lock", cfg.lockOnRemoval ? "Enabled" : "Disabled"),
                ("Demote on Unplug", cfg.demoteOnRemoval ? "Travel Profile" : "Disabled"),
                ("Auto-Restore", cfg.restoreOnInsert ? "Enabled" : "Disabled"),
                ("Connected Keys", "\(keys.count)"),
                ("Primary Token", primaryName)
            ])

        case "--honeypot-status":
            let cfg = config.hardwareDefense.honeypot
            let incidents = HoneypotLedger.loadRecentIncidents()
            let portsStr = cfg.trapPorts.map(String.init).joined(separator: ", ")
            printBox(title: "PostureFlow Honeypot Decoy Traps & LAN Defense", rows: [
                ("Traps Master", cfg.enabled ? "Enabled" : "Disabled"),
                ("Trap Ports", portsStr),
                ("Auto-ban via pf", cfg.autoBlockOffenders ? "Enabled (pfctl)" : "Disabled"),
                ("Total Incidents", "\(incidents.count)")
            ])

        case "--dns-status":
            let report = EncryptedDNSManager.evaluateDNSStatus(mode: config.activeProfile, config: config.encryptedDNS)
            printBox(title: "PostureFlow macOS Profile-Aware Encrypted DNS", rows: [
                ("DNS Engine", config.encryptedDNS.enabled ? "Active" : "Disabled"),
                ("Encryption Mode", report.isEncrypted ? "Encrypted (DoT/DoH)" : "Standard LAN"),
                ("Anti-Leak (Pt 53)", report.isPort53Blocked ? "BLOCKED (Dropped)" : "Open"),
                ("DNSSEC Enforced", report.dnssecEnforced ? "Enabled" : "Disabled"),
                ("Active Resolvers", report.activeResolvers.joined(separator: ", ")),
                ("Description", report.description)
            ])

        case "--cloak-status":
            let awsPath = CredentialCloakEngine.awsCredentialsURL.path
            let awsExists = FileManager.default.fileExists(atPath: awsPath)
            var awsCloaked = false
            if awsExists, let attrs = try? FileManager.default.attributesOfItem(atPath: awsPath),
               let perms = attrs[.posixPermissions] as? NSNumber {
                awsCloaked = (perms.intValue == 0)
            }
            let extendedPresent = CredentialCloakEngine.extendedSecretTargets.filter {
                FileManager.default.fileExists(atPath: $0.resolvedURL().path)
            }
            printBox(title: "PostureFlow Developer Credential Cloaking", rows: [
                ("Cloak Engine", config.credentialCloaking.enabled ? "Enabled" : "Disabled"),
                ("AWS File Present", awsExists ? "Yes" : "No ~/.aws/credentials"),
                ("AWS Cloaked (000)", awsCloaked ? "CLOAKED (000)" : "Uncloaked (Readable)"),
                ("Extended Secrets", extendedPresent.isEmpty ? "None detected" : extendedPresent.map(\.name).joined(separator: ", ")),
                ("BSD UF_IMMUTABLE", config.credentialCloaking.applyImmutableFlag ? "Enabled" : "Disabled"),
                ("Auto-Purge SSH", config.credentialCloaking.purgeSSHAgentOnLeaveDev ? "On Leave Dev" : "Disabled"),
                ("Vault Auto-Lock", config.credentialCloaking.lockPasswordManagers ? "1Password / Bitwarden" : "Disabled")
            ])

        case "--uncloak":
            let awsOK = CredentialCloakEngine.setAWSCredentialsCloaked(false, useImmutableFlag: true)
            let extCount = CredentialCloakEngine.setExtendedSecretsCloaked(false, useImmutableFlag: true)
            if awsOK {
                print("✔ Restored permissions (0600) & cleared immutable flags on ~/.aws/credentials and \(extCount) extended secret file(s).")
            } else {
                print("⚠️ Could not uncloak ~/.aws/credentials (file may not exist or permission denied).")
            }

        case "--evil-twin-check":
            let currentGW = AntiEvilTwinDetector.resolveGatewayMAC()
            printBox(title: "PostureFlow Anti-Evil Twin Network Verification", rows: [
                ("Gateway MAC", currentGW ?? "Unknown"),
                ("Fingerprinted APs", "\(config.trustedNetworks.count)")
            ])
            for (ssid, fp) in config.trustedNetworks {
                print("  • \(ssid): BSSID=\(fp.bssid ?? "*") GW=\(fp.gatewayMAC ?? "*") [\(fp.targetMode.displayName)]")
            }

        case "--check-update":
            let report = UpdateChecker.checkForUpdates(fetchRemote: true)
            printBox(title: "PostureFlow Cross-Machine Update & Sync Check", rows: [
                ("Current Version", "v\(report.currentVersion)"),
                ("Branch", report.branch),
                ("Commits Behind", "\(report.commitsBehind)"),
                ("Commits Ahead", "\(report.commitsAhead)"),
                ("Local Dirty Files", "\(report.dirtyFilesCount)"),
                ("Status", report.updateAvailable ? "UPDATE AVAILABLE" : "UP TO DATE")
            ])
            if let repo = report.repoPath {
                print("  Repository : \(repo)")
            }
            if let local = report.localCommit {
                print("  Local HEAD : \(local)")
            }
            if let remote = report.remoteCommit {
                print("  Remote HEAD: \(remote)")
            }
            if !report.incomingCommits.isEmpty {
                print("\n  Incoming Commits on origin/\(report.branch):")
                for commit in report.incomingCommits {
                    print("    • \(commit)")
                }
                print("\n  Run 'postureflow --update' to fast-forward while preserving local changes.")
            }

        case "--update":
            let result = UpdateChecker.applyUpdate()
            if result.success {
                print("✔ \(result.message)")
            } else {
                print("⚠️ \(result.message)")
                exit(1)
            }

        case "--restore":
            print("Restoring default network & power settings...")
            var updated = config
            updated.activeProfile = .work
            try? updated.save()
            var netState = SharedNetworkFilterState.load()
            netState.activeMode = .work
            netState.updatedAt = Date()
            try? netState.save()

            switch CLIHelperBridge.restoreDefaults() {
            case .success(true):
                print("✔ Flushed pfctl anchor and restored default network/power settings.")
            default:
                print("✔ Reset active profile config to default (Work). (Privileged helper unavailable to flush pfctl.)")
            }

        case "--mcp", "mcp":
            PostureFlowMCPServer.runStdioServer()
            exit(0)

        default:
            print("Error: Unknown argument '\(command)'")
            printUsage()
            exit(1)
        }
    }
}
