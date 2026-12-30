import Foundation
import CoreBluetooth
import PostureFlowShared

/// Monitors Bluetooth signal strength (RSSI) to paired device for Walk-Away Auto-Lock on macOS.
/// Serializes CoreBluetooth/watchdog state on `queue`, publishes UI state strictly on `DispatchQueue.main`,
/// and throttles BLE discovery updates to avoid flooding the main queue.
public final class ProximityEngine: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    private var centralManager: CBCentralManager?
    private var config: ProximityConfig = ProximityConfig()
    private var isCurrentlyLocked: Bool = false
    private var secondsOutOfRange: Int = 0
    private var lastInRangeDate: Date?
    private var trackedRSSI: Int?
    private var watchdogTimer: DispatchSourceTimer?
    private var onAction: (@Sendable (ProximityAction) -> Void)?
    private let queue = DispatchQueue(label: "com.postureflow.proximity", qos: .utility)

    // Throttled snapshot of discovered BLE devices (flushed to @Published on main at <= 1 Hz)
    private var pendingDevices: [String: ProximityDevice] = [:]
    private var lastUIDeviceFlush: Date = .distantPast

    @Published public private(set) var discoveredDevices: [ProximityDevice] = []
    @Published public private(set) var currentTrackedRSSI: Int?

    public override init() {
        super.init()
    }

    public func start(
        config: ProximityConfig,
        onAction: @escaping @Sendable (ProximityAction) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.config = config
            self.onAction = onAction
            self.isCurrentlyLocked = false
            self.secondsOutOfRange = 0
            self.lastInRangeDate = nil

            guard config.enabled else {
                self.stopLocked()
                return
            }

            if self.centralManager == nil {
                self.centralManager = CBCentralManager(delegate: self, queue: self.queue)
            } else if self.centralManager?.state == .poweredOn {
                self.startScanningLocked()
            }

            self.startWatchdogTimerLocked()
        }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    private func stopLocked() {
        watchdogTimer?.cancel()
        watchdogTimer = nil
        centralManager?.stopScan()
        trackedRSSI = nil
        DispatchQueue.main.async { [weak self] in
            self?.currentTrackedRSSI = nil
        }
    }

    private func startScanningLocked() {
        centralManager?.scanForPeripherals(
            withServices: nil,
            options: [CBCentralManagerScanOptionAllowDuplicatesKey: true]
        )
    }

    private func startWatchdogTimerLocked() {
        watchdogTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0)
        timer.setEventHandler { [weak self] in
            self?.tickWatchdogLocked()
        }
        watchdogTimer = timer
        timer.resume()
    }

    private func tickWatchdogLocked() {
        guard config.enabled else { return }

        if let lastInRange = lastInRangeDate {
            let elapsed = Int(Date().timeIntervalSince(lastInRange))
            secondsOutOfRange = elapsed
            if elapsed > 3 {
                trackedRSSI = nil
                DispatchQueue.main.async { [weak self] in
                    self?.currentTrackedRSSI = nil
                }
            }
        } else {
            secondsOutOfRange += 1
        }

        let action = ProximityEvaluator.evaluateProximity(
            currentRssi: trackedRSSI,
            secondsOutOfRange: secondsOutOfRange,
            config: config,
            isCurrentlyLocked: isCurrentlyLocked
        )

        switch action {
        case .lockSession:
            isCurrentlyLocked = true
            onAction?(action)
        case .restoreSession:
            isCurrentlyLocked = false
            onAction?(action)
        case .none:
            break
        }
    }

    // MARK: - CBCentralManagerDelegate (invoked on `self.queue`)

    public func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn && config.enabled {
            startScanningLocked()
        }
    }

    public func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        let rssiVal = RSSI.intValue
        // CoreBluetooth uses 127 to signify an unavailable RSSI reading
        guard rssiVal != 127 else { return }

        let name = peripheral.name ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? "Unknown BLE Device"
        let identifier = peripheral.identifier.uuidString

        // Prefer strict identifier matching; allow explicit non-generic name match only if no UUID is configured
        let matchesTarget: Bool
        if let targetID = config.targetDeviceIdentifier, !targetID.isEmpty {
            matchesTarget = (targetID == identifier)
        } else if let targetName = config.targetDeviceName, !targetName.isEmpty, targetName != "Unknown BLE Device" {
            matchesTarget = (targetName == name)
        } else {
            matchesTarget = false
        }

        if matchesTarget {
            trackedRSSI = rssiVal
            // Only reset out-of-range countdown when RSSI actually meets the configured threshold
            if rssiVal >= config.rssiThresholdDbm {
                lastInRangeDate = Date()
                secondsOutOfRange = 0
            }
            DispatchQueue.main.async { [weak self] in
                self?.currentTrackedRSSI = rssiVal
            }
        }

        // Batch discovered BLE devices and flush to UI at <= 1 Hz to avoid main-queue flooding
        if pendingDevices[identifier] != nil || pendingDevices.count < 30 {
            pendingDevices[identifier] = ProximityDevice(
                name: name,
                identifier: identifier,
                rssi: rssiVal,
                lastSeen: Date()
            )
        }

        let now = Date()
        if now.timeIntervalSince(lastUIDeviceFlush) >= 1.0 {
            lastUIDeviceFlush = now
            let snapshot = Array(pendingDevices.values).sorted { $0.rssi > $1.rssi }
            DispatchQueue.main.async { [weak self] in
                self?.discoveredDevices = snapshot
            }
        }
    }

    deinit {
        watchdogTimer?.cancel()
        watchdogTimer = nil
    }
}
