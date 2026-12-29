import Foundation
import PostureFlowShared

/// Thread-safe one-shot guard ensuring a `CheckedContinuation` is resumed exactly once,
/// preventing both continuation leaks and double-resume runtime traps on XPC races.
private final class OnceContinuation<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?

    init(_ continuation: CheckedContinuation<T, Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func resume(throwing error: Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}

/// Asynchronous typed client for communicating with the root helper daemon via Mach XPC.
public final class XPCClient: @unchecked Sendable {
    public static let shared = XPCClient()

    private var connection: NSXPCConnection?
    private let queue = DispatchQueue(label: "com.postureflow.xpcclient")

    public init() {}

    private func getOrCreateConnection() -> NSXPCConnection {
        queue.sync {
            if let conn = self.connection {
                return conn
            }

            let conn = NSXPCConnection(machServiceName: PostureFlowIPCConstants.machServiceName)
            conn.remoteObjectInterface = NSXPCInterface(with: PostureFlowHelperProtocol.self)

            conn.interruptionHandler = { [weak self] in
                NSLog("[XPCClient] Connection to helper interrupted")
                self?.queue.async {
                    self?.connection = nil
                }
            }

            conn.invalidationHandler = { [weak self] in
                NSLog("[XPCClient] Connection to helper invalidated")
                self?.queue.async {
                    self?.connection = nil
                }
            }

            conn.resume()
            self.connection = conn
            return conn
        }
    }

    private func callHelper<T>(_ body: @escaping (PostureFlowHelperProtocol, OnceContinuation<T>) -> Void) async throws -> T {
        let conn = getOrCreateConnection()
        return try await withCheckedThrowingContinuation { rawContinuation in
            let once = OnceContinuation(rawContinuation)
            guard let helper = conn.remoteObjectProxyWithErrorHandler({ error in
                once.resume(throwing: error)
            }) as? PostureFlowHelperProtocol else {
                once.resume(throwing: NSError(
                    domain: "PostureFlow",
                    code: -2,
                    userInfo: [NSLocalizedDescriptionKey: "Failed to create XPC proxy for PostureFlowHelper"]
                ))
                return
            }
            body(helper, once)
        }
    }

    /// Queries daemon version
    public func getVersion() async throws -> String {
        try await callHelper { helper, once in
            helper.getVersion { version in
                once.resume(returning: version)
            }
        }
    }

    /// Queries live system state
    public func querySystemState() async throws -> (mode: PostureMode, isFirewallActive: Bool, isLowPower: Bool, isStealth: Bool) {
        try await callHelper { helper, once in
            helper.querySystemState { modeStr, isPF, isLowPower, isStealth, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    let mode = PostureMode(rawValue: modeStr) ?? .work
                    once.resume(returning: (mode, isPF, isLowPower, isStealth))
                }
            }
        }
    }

    /// Instructs the daemon to switch security posture
    public func applyPosture(mode: PostureMode) async throws -> Bool {
        try await callHelper { helper, once in
            helper.applyPosture(mode: mode.rawValue) { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }

    /// Restores factory firewall state and disables lockdown
    public func restoreDefaults() async throws -> Bool {
        try await callHelper { helper, once in
            helper.restoreFirewallDefaults { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }

    /// Blocks a malicious peer IP via Packet Filter
    public func blockOffenderIP(ip: String) async throws -> Bool {
        try await callHelper { helper, once in
            helper.blockOffenderIP(ip: ip) { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }

    /// Engages emergency sensor privacy kill switch
    public func emergencyKillSensors() async throws -> Bool {
        try await callHelper { helper, once in
            helper.emergencyKillSensors { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }

    /// Restores audio and sensor privacy settings
    public func restoreSensors() async throws -> Bool {
        try await callHelper { helper, once in
            helper.restoreSensors { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }

    /// Immediately locks the desktop session
    public func lockScreen() async throws -> Bool {
        try await callHelper { helper, once in
            helper.lockScreen { success, error in
                if let err = error {
                    once.resume(throwing: NSError(domain: "PostureFlow", code: -1, userInfo: [NSLocalizedDescriptionKey: err]))
                } else {
                    once.resume(returning: success)
                }
            }
        }
    }
}
