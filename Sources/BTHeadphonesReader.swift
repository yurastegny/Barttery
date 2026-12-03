import IOBluetooth
import Foundation
import ObjectiveC
import OSLog

// Reads battery level from Bluetooth Classic headphones via private IOBluetoothDevice methods.
// headsetBattery — level received via HFP +IPHONEACCEV / +XAPLEACC.
// batteryPercentSingle — fallback for single-cell BT devices.
class BTHeadphonesReader: NSObject {
    var onUpdate: (([AccessoryBattery]) -> Void)?

    private var connectNote: IOBluetoothUserNotification?
    private var disconnectNotes: [String: IOBluetoothUserNotification] = [:]
    private var timer: Timer?
    private let logger = Logger(subsystem: "me.yura.barttery", category: "BluetoothBattery")
    private var lastDiagnostic: String?
    private var pendingProbe: Process?
    private var generation = 0

    func startMonitoring() {
        connectNote = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
        read()
        timer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.read()
        }
    }

    func readOnce() { read() }

    private func read() {
        generation += 1
        let currentGeneration = generation
        guard let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }
        var result: [AccessoryBattery] = []
        var diagnostics: [String] = []
        var missingHeadsets = Set<String>()
        for device in devices {
            guard device.isConnected(), let name = device.name else { continue }
            let lower = name.lowercased()
            guard !lower.contains("airpod") else { continue }
            // Try every other connected Bluetooth device, not just headphones: some
            // third-party peripherals publish their level through the same private
            // IOBluetoothDevice battery selectors.
            let level = Self.privateBatteryLevel(device)
            diagnostics.append("\(name): \(level.map(String.init) ?? "unavailable")")
            let address = AccessoryReader.normalizedAddress(device.addressString)
            let headset = [0x0404, 0x0408, 0x0418].contains(device.classOfDevice & 0x1ffc)
            guard let level else {
                if headset, let address { missingHeadsets.insert(address) }
                continue
            }
            result.append(AccessoryBattery(name: name, level: level, charging: false,
                                           updatedAt: Date(), chargingKnown: false,
                                           deviceID: address.map { "bt:\($0)" }, bluetoothAddress: address,
                                           isBluetoothHeadset: headset))
        }
        let diagnostic = diagnostics.sorted().joined(separator: ", ")
        if diagnostic != lastDiagnostic {
            logger.notice("Classic Bluetooth: \(result.count) battery readings from \(diagnostics.count) connected devices (\(diagnostic, privacy: .private))")
            lastDiagnostic = diagnostic
        }
        let localReadings = result
        let requestedAddresses = missingHeadsets
        DispatchQueue.main.async { [weak self] in
            guard let self, generation == currentGeneration else { return }
            guard !requestedAddresses.isEmpty else { onUpdate?(localReadings); return }
            probeFreshProcess { [weak self] levels in
                guard let self, generation == currentGeneration else { return }
                let fallback = devices.compactMap { device -> AccessoryBattery? in
                    guard device.isConnected(), let name = device.name,
                          let address = AccessoryReader.normalizedAddress(device.addressString),
                          requestedAddresses.contains(address), let level = levels[address] else { return nil }
                    return AccessoryBattery(name: name, level: level, charging: false,
                                            updatedAt: Date(), chargingKnown: false,
                                            deviceID: "bt:\(address)", bluetoothAddress: address,
                                            isBluetoothHeadset: true)
                }
                if !fallback.isEmpty {
                    logger.notice("Fresh Bluetooth probe recovered \(fallback.count) headset battery readings")
                }
                onUpdate?(localReadings + fallback)
            }
        }
    }

    /// IOBluetooth can retain a stale device object after a reconnect. Read from
    /// a fresh process only when the connected headset has no local reading.
    private func probeFreshProcess(completion: @escaping ([String: Int]) -> Void) {
        if let previous = pendingProbe, previous.isRunning { previous.terminate() }
        guard let executable = Bundle.main.executableURL else { completion([:]); return }
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = ["--read-classic-bluetooth-battery"]
        process.standardOutput = output
        process.terminationHandler = { [weak self] finished in
            let levels = (try? JSONDecoder().decode([String: Int].self,
                          from: output.fileHandleForReading.readDataToEndOfFile())) ?? [:]
            DispatchQueue.main.async {
                guard let self, self.pendingProbe === finished else { return }
                self.pendingProbe = nil
                completion(levels)
            }
        }
        do {
            try process.run()
            pendingProbe = process
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak process] in
                if let process, process.isRunning { process.terminate() }
            }
        } catch {
            completion([:])
        }
    }

    static func writeBatterySnapshot() {
        var levels: [String: Int] = [:]
        for device in (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []) where device.isConnected() {
            guard let address = AccessoryReader.normalizedAddress(device.addressString),
                  let level = privateBatteryLevel(device) else { continue }
            levels[address] = level
        }
        if let data = try? JSONEncoder().encode(levels) { FileHandle.standardOutput.write(data) }
    }

    // IOBluetooth uses different return types for the HFP and accessory getters.
    // In particular, the accessory getters only define the low byte of the result.
    private static func privateBatteryLevel(_ device: IOBluetoothDevice) -> Int? {
        for name in ["headsetBattery", "batteryPercentSingle", "batteryPercentCombined"] {
            let sel = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(type(of: device), sel),
                  let encoding = method_getTypeEncoding(method) else { continue }
            let imp = method_getImplementation(method)
            let level: Int
            switch String(cString: encoding).first {
            case "C":
                typealias Getter = @convention(c) (AnyObject, Selector) -> UInt8
                level = Int(unsafeBitCast(imp, to: Getter.self)(device, sel))
            case "q":
                typealias Getter = @convention(c) (AnyObject, Selector) -> Int64
                level = Int(unsafeBitCast(imp, to: Getter.self)(device, sel))
            case "i":
                typealias Getter = @convention(c) (AnyObject, Selector) -> Int32
                level = Int(unsafeBitCast(imp, to: Getter.self)(device, sel))
            default:
                continue
            }
            if (1...100).contains(level) { return level }
        }
        return nil
    }

    @objc private func deviceConnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.read() }
        let key = AccessoryReader.normalizedAddress(device.addressString) ?? device.name ?? "unknown"
        // Reconnects used to append a fresh notification every time, leaving old
        // ones registered forever (and firing duplicate reads).
        disconnectNotes[key]?.unregister()
        if let n = device.register(forDisconnectNotification: self, selector: #selector(deviceDisconnected(_:device:))) {
            disconnectNotes[key] = n
        }
    }

    @objc private func deviceDisconnected(_ note: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let key = AccessoryReader.normalizedAddress(device.addressString) ?? device.name ?? "unknown"
        disconnectNotes.removeValue(forKey: key)
        read()
    }
}
