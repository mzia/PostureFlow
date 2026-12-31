import Foundation
import SystemExtensions
import NetworkExtension
import PostureFlowShared

/// Lifecycle status for PostureFlow macOS System Extensions (`PostureFlowNetExtension` / `PostureFlowESExtension`).
public enum SystemExtensionActivationState: String, Sendable, Equatable {
    case inactive = "Not Installed"
    case awaitingUserApproval = "Awaiting Approval in System Settings → Privacy & Security"
    case active = "Active"
    case failed = "Failed"
}

/// Manages activation and configuration of PostureFlow's macOS System Extensions (`OSSystemExtensionManager`),
/// `NEFilterManager` (per-process content filter), and `NEDNSSettingsManager` (system-wide encrypted DNS).
public final class SystemExtensionCoordinator: NSObject, OSSystemExtensionRequestDelegate, @unchecked Sendable {
    public static let shared = SystemExtensionCoordinator()

    public static let netExtensionBundleID = "io.github.mzia.postureflow.net-extension"
    public static let esExtensionBundleID = "io.github.mzia.postureflow.es-extension"

    private let queue = DispatchQueue(label: "com.postureflow.sysext")
    private var statusCallback: ((SystemExtensionActivationState, String) -> Void)?

    public override init() {
        super.init()
    }

    /// Requests activation of `PostureFlowNetExtension` (`NEFilterDataProvider`).
    /// Requires `PostureFlow.app` to be signed with Developer ID and run from `/Applications`.
    public func activateNetworkExtension(onStatus: @escaping (SystemExtensionActivationState, String) -> Void) {
        submitRequest(identifier: Self.netExtensionBundleID, deactivate: false, onStatus: onStatus)
    }

    /// Requests deactivation of `PostureFlowNetExtension`.
    public func deactivateNetworkExtension(onStatus: @escaping (SystemExtensionActivationState, String) -> Void) {
        submitRequest(identifier: Self.netExtensionBundleID, deactivate: true, onStatus: onStatus)
    }

    /// Requests activation of `PostureFlowESExtension` (`EndpointSecurity.framework`) once Apple entitlement is granted.
    public func activateEndpointSecurityExtension(onStatus: @escaping (SystemExtensionActivationState, String) -> Void) {
        submitRequest(identifier: Self.esExtensionBundleID, deactivate: false, onStatus: onStatus)
    }

    private func submitRequest(
        identifier: String,
        deactivate: Bool,
        onStatus: @escaping (SystemExtensionActivationState, String) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.statusCallback = onStatus
            let request: OSSystemExtensionRequest = deactivate
                ? OSSystemExtensionRequest.deactivationRequest(forExtensionWithIdentifier: identifier, queue: self.queue)
                : OSSystemExtensionRequest.activationRequest(forExtensionWithIdentifier: identifier, queue: self.queue)
            request.delegate = self
            OSSystemExtensionManager.shared.submitRequest(request)
        }
    }

    // MARK: - OSSystemExtensionRequestDelegate

    public func request(
        _ request: OSSystemExtensionRequest,
        actionForReplacingExtension existing: OSSystemExtensionProperties,
        withExtension ext: OSSystemExtensionProperties
    ) -> OSSystemExtensionRequest.ReplacementAction {
        NSLog("[SystemExtension] Upgrading %@ (%@ -> %@)", request.identifier, existing.bundleShortVersion, ext.bundleShortVersion)
        return .replace
    }

    public func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        NSLog("[SystemExtension] %@ requires user approval in System Settings", request.identifier)
        statusCallback?(.awaitingUserApproval, "Approve PostureFlow in System Settings → General → Login Items & Extensions")
    }

    public func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        switch result {
        case .completed:
            NSLog("[SystemExtension] %@ activation completed", request.identifier)
            statusCallback?(.active, "System Extension active")
            if request.identifier == Self.netExtensionBundleID {
                configureContentFilter(enabled: true)
            }
        case .willCompleteAfterReboot:
            NSLog("[SystemExtension] %@ will complete after reboot", request.identifier)
            statusCallback?(.active, "System Extension installed (reboot required to complete)")
        @unknown default:
            statusCallback?(.active, "System Extension state updated")
        }
    }

    public func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) {
        NSLog("[SystemExtension] %@ failed: %@", request.identifier, error.localizedDescription)
        statusCallback?(.failed, error.localizedDescription)
    }

    // MARK: - NEFilterManager (Per-Process Content Filter)

    /// Enables or disables `NEFilterManager` pointing to `PostureFlowNetExtension`.
    public func configureContentFilter(enabled: Bool, completion: ((Error?) -> Void)? = nil) {
        let manager = NEFilterManager.shared()
        manager.loadFromPreferences { loadError in
            if let loadError = loadError {
                NSLog("[NEFilterManager] Load failed: %@", loadError.localizedDescription)
                completion?(loadError)
                return
            }

            let providerConfig = NEFilterProviderConfiguration()
            providerConfig.filterSockets = true
            providerConfig.filterPackets = false
            providerConfig.filterDataProviderBundleIdentifier = Self.netExtensionBundleID
            providerConfig.organization = "PostureFlow"

            manager.localizedDescription = "PostureFlow Per-Process Egress & AI Port Filter"
            manager.providerConfiguration = providerConfig
            manager.isEnabled = enabled

            manager.saveToPreferences { saveError in
                if let saveError = saveError {
                    NSLog("[NEFilterManager] Save failed: %@", saveError.localizedDescription)
                } else {
                    NSLog("[NEFilterManager] Content filter saved (enabled=%d)", enabled ? 1 : 0)
                }
                completion?(saveError)
            }
        }
    }

    // MARK: - NEDNSSettingsManager (Native System-Wide Encrypted DoT/DoH)

    /// Configures native macOS kernel-enforced DNS-over-TLS via `NEDNSSettingsManager`.
    public func configureEncryptedDNS(config: EncryptedDNSConfig, completion: ((Error?) -> Void)? = nil) {
        let manager = NEDNSSettingsManager.shared()
        manager.loadFromPreferences { loadError in
            if let loadError = loadError {
                NSLog("[NEDNSSettingsManager] Load failed: %@", loadError.localizedDescription)
                completion?(loadError)
                return
            }

            if config.enabled && config.dnsOverTLS {
                let servers = config.primaryServers.isEmpty ? ["9.9.9.9", "149.112.112.112"] : config.primaryServers
                let dotSettings = NEDNSOverTLSSettings(servers: servers)
                dotSettings.serverName = servers.first == "1.1.1.1" ? "cloudflare-dns.com" : "dns.quad9.net"
                manager.dnsSettings = dotSettings
                manager.localizedDescription = "PostureFlow Encrypted DNS (DoT)"
                manager.saveToPreferences { saveError in
                    completion?(saveError)
                }
            } else {
                manager.removeFromPreferences { removeError in
                    completion?(removeError)
                }
            }
        }
    }
}
