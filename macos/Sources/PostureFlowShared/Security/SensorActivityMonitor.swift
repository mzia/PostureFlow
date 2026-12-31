import Foundation
import CoreAudio
import CoreMediaIO

/// Snapshot of live hardware sensor usage (camera/mic) and FIDO2/TCC hygiene.
public struct HardwareHygieneReport: Codable, Sendable, Equatable {
    public let isCameraInUse: Bool
    public let isMicrophoneInUse: Bool
    public let fido2SSHKeys: [String]
    public let softwareSSHKeys: [String]
    public let touchIDSudoEnabled: Bool
    public let tccHighRiskEntries: [TCCGrantSummary]

    public init(
        isCameraInUse: Bool = false,
        isMicrophoneInUse: Bool = false,
        fido2SSHKeys: [String] = [],
        softwareSSHKeys: [String] = [],
        touchIDSudoEnabled: Bool = false,
        tccHighRiskEntries: [TCCGrantSummary] = []
    ) {
        self.isCameraInUse = isCameraInUse
        self.isMicrophoneInUse = isMicrophoneInUse
        self.fido2SSHKeys = fido2SSHKeys
        self.softwareSSHKeys = softwareSSHKeys
        self.touchIDSudoEnabled = touchIDSudoEnabled
        self.tccHighRiskEntries = tccHighRiskEntries
    }
}

/// Summary of a macOS TCC privacy grant discovered in system TCC.db.
public struct TCCGrantSummary: Codable, Sendable, Equatable {
    public let service: String
    public let client: String
    public let allowed: Bool

    public init(service: String, client: String, allowed: Bool) {
        self.service = service
        self.client = client
        self.allowed = allowed
    }
}

/// Native macOS CoreMediaIO / CoreAudio live sensor detector and FIDO2 / TCC auditor.
public final class SensorActivityMonitor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.postureflow.sensor-activity")
    private var isObserving = false
    private var audioDeviceIDs: [AudioObjectID] = []
    private var onStateChange: ((_ cameraActive: Bool, _ micActive: Bool) -> Void)?

    public init() {}

    /// Queries CoreMediaIO (`kCMIODevicePropertyDeviceIsRunningSomewhere`) to check if any webcam is active.
    public static func isAnyCameraActive() -> Bool {
        var prop = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }

        let count = Int(dataSize) / MemoryLayout<CMIODeviceID>.stride
        var devices = [CMIODeviceID](repeating: 0, count: count)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &prop, 0, nil, dataSize, &used, &devices) == noErr else {
            return false
        }

        var runningProp = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )

        for dev in devices {
            var isRunning: UInt32 = 0
            let size = UInt32(MemoryLayout<UInt32>.size)
            var bytesUsed: UInt32 = 0
            if CMIOObjectGetPropertyData(dev, &runningProp, 0, nil, size, &bytesUsed, &isRunning) == noErr,
               isRunning != 0 {
                return true
            }
        }
        return false
    }

    /// Queries CoreAudio (`kAudioDevicePropertyDeviceIsRunningSomewhere`) to check if any audio input is active.
    public static func isAnyMicrophoneActive() -> Bool {
        for dev in enumerateAudioInputDevices() {
            var prop = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var isRunning: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            if AudioObjectGetPropertyData(dev, &prop, 0, nil, &size, &isRunning) == noErr,
               isRunning != 0 {
                return true
            }
        }
        return false
    }

    private static func enumerateAudioInputDevices() -> [AudioObjectID] {
        var prop = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &prop, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.stride
        var devices = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &prop, 0, nil, &dataSize, &devices) == noErr else {
            return []
        }

        return devices.filter { dev in
            var streamProp = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            return AudioObjectGetPropertyDataSize(dev, &streamProp, 0, nil, &streamSize) == noErr && streamSize > 0
        }
    }

    /// Registers zero-polling CoreAudio listeners for microphone activation events.
    public func startObserving(onChange: @escaping (_ cameraActive: Bool, _ micActive: Bool) -> Void) {
        queue.async { [weak self] in
            guard let self = self, !self.isObserving else { return }
            self.isObserving = true
            self.onStateChange = onChange

            let inputDevices = Self.enumerateAudioInputDevices()
            self.audioDeviceIDs = inputDevices

            for dev in inputDevices {
                var prop = AudioObjectPropertyAddress(
                    mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                    mScope: kAudioDevicePropertyScopeInput,
                    mElement: kAudioObjectPropertyElementMain
                )
                AudioObjectAddPropertyListenerBlock(dev, &prop, self.queue) { [weak self] _, _ in
                    guard let self = self else { return }
                    let cam = Self.isAnyCameraActive()
                    let mic = Self.isAnyMicrophoneActive()
                    self.onStateChange?(cam, mic)
                }
            }
        }
    }

    /// Audits `~/.ssh/*.pub` for FIDO2 hardware keys (`sk-ssh-ed25519` / `sk-ecdsa`) vs software keys.
    public static func auditSSHKeys(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> (fido2: [String], software: [String]) {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        guard let items = try? FileManager.default.contentsOfDirectory(at: sshDir, includingPropertiesForKeys: nil) else {
            return ([], [])
        }

        var fido2: [String] = []
        var software: [String] = []

        for url in items where url.pathExtension == "pub" {
            guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("sk-ssh-ed25519@openssh.com") || trimmed.hasPrefix("sk-ecdsa-sha2-nistp256@openssh.com") {
                fido2.append(url.lastPathComponent)
            } else if trimmed.hasPrefix("ssh-") || trimmed.hasPrefix("ecdsa-") {
                software.append(url.lastPathComponent)
            }
        }

        return (fido2.sorted(), software.sorted())
    }

    /// Checks whether Touch ID (`pam_tid.so`) or FIDO2 (`pam_u2f.so`) is enabled for `sudo`.
    public static func isHardwareSudoEnabled() -> Bool {
        for pamFile in ["/etc/pam.d/sudo_local", "/etc/pam.d/sudo"] {
            guard let content = try? String(contentsOfFile: pamFile, encoding: .utf8) else { continue }
            for line in content.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("#") { continue }
                if trimmed.contains("pam_tid.so") || trimmed.contains("pam_u2f.so") {
                    return true
                }
            }
        }
        return false
    }

    /// Audits system-wide TCC database (`/Library/Application Support/com.apple.TCC/TCC.db`) for high-risk grants.
    public static func auditSystemTCC() -> [TCCGrantSummary] {
        let dbPath = "/Library/Application Support/com.apple.TCC/TCC.db"
        guard FileManager.default.isReadableFile(atPath: dbPath) else { return [] }

        let sql = """
        SELECT service, client, auth_value FROM access \
        WHERE service IN ('kTCCServiceScreenCapture', 'kTCCServiceAccessibility', 'kTCCServiceSystemPolicyAllFiles') \
        AND auth_value = 2;
        """
        let result = ProcessRunner.run("/usr/bin/sqlite3", arguments: ["-readonly", dbPath, sql])
        guard result.success else { return [] }

        return parseTCCQueryOutput(result.stdout)
    }

    /// Parses pipe-delimited `sqlite3` TCC query rows (`service|client|auth_value`).
    public static func parseTCCQueryOutput(_ output: String) -> [TCCGrantSummary] {
        var grants: [TCCGrantSummary] = []
        for line in output.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.components(separatedBy: "|")
            guard parts.count >= 3 else { continue }
            grants.append(TCCGrantSummary(
                service: parts[0],
                client: parts[1],
                allowed: parts[2] == "2"
            ))
        }
        return grants
    }

    /// Produces a complete snapshot report of live camera/mic activity, FIDO2 SSH keys, and TCC posture.
    public static func captureReport() -> HardwareHygieneReport {
        let keys = auditSSHKeys()
        return HardwareHygieneReport(
            isCameraInUse: isAnyCameraActive(),
            isMicrophoneInUse: isAnyMicrophoneActive(),
            fido2SSHKeys: keys.fido2,
            softwareSSHKeys: keys.software,
            touchIDSudoEnabled: isHardwareSudoEnabled(),
            tccHighRiskEntries: auditSystemTCC()
        )
    }
}
