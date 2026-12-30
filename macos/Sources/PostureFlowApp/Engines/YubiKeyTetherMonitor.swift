import Foundation
import PostureFlowShared

/// Background presence monitor for YubiKey physical hardware tokens on macOS.
/// Uses a `DispatchSourceTimer` on a background queue and only polls when enabled,
/// avoiding main-thread blocking and `Timer` retain leaks in `deinit`.
public final class YubiKeyTetherMonitor: @unchecked Sendable {
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.postureflow.yubikeytether", qos: .utility)
    private var wasPresent: Bool = false
    private var savedProfileBeforeDemote: PostureMode?
    private var config: YubikeyTetherConfig = YubikeyTetherConfig()
    private var interval: TimeInterval = 2.0
    private var onAction: (@Sendable (YubiKeyTetherAction) -> Void)?

    public init() {}

    /// Starts monitoring USB presence off the main thread whenever `config.enabled` is true.
    public func start(
        interval: TimeInterval = 2.0,
        config: YubikeyTetherConfig,
        onAction: @escaping @Sendable (YubiKeyTetherAction) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.interval = max(1.0, interval)
            self.config = config
            self.onAction = onAction
            self.reconcileTimerLocked()
        }
    }

    /// Updates active tethering configuration dynamically, starting or pausing polling as needed.
    public func update(config: YubikeyTetherConfig) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.config = config
            self.reconcileTimerLocked()
        }
    }

    public func setSavedProfileBeforeDemote(_ profile: PostureMode?) {
        queue.async { [weak self] in
            self?.savedProfileBeforeDemote = profile
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.cancelTimerLocked()
        }
    }

    private func isTargetPresent(_ devices: [YubikeyDevice], config: YubikeyTetherConfig) -> Bool {
        if let targetSerial = config.targetSerial, !targetSerial.isEmpty {
            return devices.contains { $0.serial == targetSerial }
        }
        return !devices.isEmpty
    }

    private func reconcileTimerLocked() {
        cancelTimerLocked()
        guard config.enabled else { return }

        // Initial presence check off the main thread using targetSerial filter
        let initialDevices = YubikeyDetector.detectYubikeys()
        self.wasPresent = isTargetPresent(initialDevices, config: config)

        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + interval, repeating: interval)
        source.setEventHandler { [weak self] in
            guard let self = self, self.config.enabled else { return }

            let currentDevices = YubikeyDetector.detectYubikeys()
            let isPresent = self.isTargetPresent(currentDevices, config: self.config)

            let action = YubikeyTetherStateEvaluator.evaluateTransition(
                wasPresent: self.wasPresent,
                isPresent: isPresent,
                config: self.config,
                savedProfileBeforeDemote: self.savedProfileBeforeDemote
            )

            self.wasPresent = isPresent

            switch action {
            case .lockAndDemote:
                self.onAction?(action)
            case .restore:
                self.savedProfileBeforeDemote = nil
                self.onAction?(action)
            case .none:
                break
            }
        }
        self.timer = source
        source.resume()
    }

    private func cancelTimerLocked() {
        timer?.cancel()
        timer = nil
    }

    deinit {
        timer?.cancel()
        timer = nil
    }
}
