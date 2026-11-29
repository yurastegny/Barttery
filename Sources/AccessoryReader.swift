import Foundation
import IOKit
import IOBluetooth

struct AccessoryBattery {
    let name: String
    let level: Int
    var charging: Bool
    var isApple: Bool = false
    /// Time of this device's last successful battery read, not its last redraw.
    var updatedAt: Date? = nil
    var chargingKnown: Bool = true
    var deviceID: String? = nil
    var bluetoothAddress: String? = nil
    var logitechModel: String? = nil
    var isBluetoothHeadset: Bool = false

    var displayID: String { deviceID ?? "name:\(name)" }
    var legacySettingsID: String { "accessory.\(displayID)" }
    var settingsID: String {
        guard deviceID == nil, let bluetoothAddress, !bluetoothAddress.isEmpty else { return legacySettingsID }
        return "accessory.bt:\(bluetoothAddress.lowercased())"
    }

    func renamed(_ displayName: String) -> AccessoryBattery {
        AccessoryBattery(name: displayName, level: level, charging: charging,
                         isApple: isApple, updatedAt: updatedAt, chargingKnown: chargingKnown,
                         deviceID: deviceID, bluetoothAddress: bluetoothAddress, logitechModel: logitechModel,
                         isBluetoothHeadset: isBluetoothHeadset)
    }

    private var isKeyboard: Bool {
        let lower = name.lowercased()
        return lower.contains("keyboard") || lower.contains(" keys") || lower.contains("k380")
            || lower.contains("k780") || lower.contains("k800") || lower.contains("k850")
    }

    private var isHeadphones: Bool {
        let lower = name.lowercased()
        return isBluetoothHeadset || lower.contains("bud") || lower.contains("headphone") || lower.contains("earphone")
    }

    private var isGameController: Bool {
        let lower = name.lowercased()
        return lower.contains("controller") || lower.contains("gamepad") || lower.contains("joystick")
    }

    private var isSpeaker: Bool {
        let lower = name.lowercased()
        return lower.contains("speaker") || lower.contains("soundbar") || lower.contains("sound bar")
    }

    private var isOtherPeripheral: Bool {
        let lower = name.lowercased()
        return isGameController || isSpeaker
            || lower.contains("remote") || lower.contains("stylus")
    }

    var icon: String {
        let lower = name.lowercased()
        if isHeadphones               { return "headphones" }
        if isKeyboard                 { return "keyboard" }
        if lower.contains("trackpad") { return "rectangle.and.hand.point.up.left" }
        if isGameController           { return "gamecontroller" }
        if isSpeaker                  { return "hifispeaker" }
        return isApple ? "magicmouse" : "computermouse"
    }

    var batteryDevice: BatteryDevice {
        let lower = name.lowercased()
        if isHeadphones               { return .headphones }
        if isKeyboard                 { return .keyboard }
        if lower.contains("trackpad") { return .trackpad }
        if isOtherPeripheral          { return .other }
        return .mouse
    }
}

class AccessoryReader: NSObject {
    static func normalizedAddress(_ address: String?) -> String? {
        guard let address else { return nil }
        let normalized = address.lowercased().filter { $0 != ":" && $0 != "-" }
        guard normalized.utf8.count == 12, normalized.allSatisfy({ $0.isHexDigit }),
              normalized != "000000000000" else { return nil }
        return normalized
    }

    var onUpdate: (([AccessoryBattery]) -> Void)?
    private var timer: Timer?
    private var disconnectNotifications: [IOBluetoothUserNotification] = []
    private var connectNotification: IOBluetoothUserNotification?

    func startMonitoring() {
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
        read()
        // Poll every 5 s for the first minute (BT may not be ready at login), then every 60 s.
        var ticks = 0
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] t in
            self?.read()
            ticks += 1
            if ticks >= 12 {
                t.invalidate()
                self?.timer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
                    self?.read()
                }
            }
        }
    }

    func readOnce() { read() }

    private func read() {
        readReturningFound(addr: "")
    }

    private func registerDisconnectNotifications() {
        disconnectNotifications.forEach { $0.unregister() }
        disconnectNotifications.removeAll()
        guard let paired = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }
        for device in paired {
            guard device.isConnected() else { continue }
            if let note = device.register(forDisconnectNotification: self, selector: #selector(deviceDisconnected(_:device:))) {
                disconnectNotifications.append(note)
            }
        }
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        // IOKit HID service appears asynchronously after BT connects — retry until found.
        guard let addr = Self.normalizedAddress(device.addressString) else { read(); return }
        retryUntilFound(addr: addr, attempts: 10, interval: 0.5)
    }

    private func retryUntilFound(addr: String, attempts: Int, interval: TimeInterval) {
        if readReturningFound(addr: addr) || attempts <= 1 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) { [weak self] in
            self?.retryUntilFound(addr: addr, attempts: attempts - 1, interval: interval)
        }
    }

    // Returns true if the device with the given BT address appeared in IOKit.
    @discardableResult
    private func readReturningFound(addr: String) -> Bool {
        var btNames: [String: String] = [:]
        if let devices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] {
            for d in devices where d.isConnected() {
                if let a = Self.normalizedAddress(d.addressString) {
                    btNames[a] = d.name ?? ""
                }
            }
        }

        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(
            kIOMainPortDefault,
            IOServiceMatching("AppleDeviceManagementHIDEventService"),
            &iter
        ) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iter) }

        var seen: [String: AccessoryBattery] = [:]
        var found = false
        var service = IOIteratorNext(iter)
        while service != IO_OBJECT_NULL {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            var cfProps: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(service, &cfProps, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = cfProps?.takeRetainedValue() as? [String: Any],
                  let battery = props["BatteryPercent"] as? Int, (0...100).contains(battery),
                  let product = props["Product"] as? String, !product.isEmpty
            else { continue }

            let vendorID = props["VendorID"] as? Int ?? 0
            // Internal components can publish a battery-like property; they are not accessories.
            guard !(props["Built-In"] as? Bool ?? false) else { continue }

            let devAddr = Self.normalizedAddress(props["DeviceAddress"] as? String)
            let transport = (props["Transport"] as? String)?.lowercased()
            let btName = devAddr.flatMap { btNames[$0] }
            guard transport?.hasPrefix("bluetooth") == true || (transport == nil && btName != nil) else { continue }
            var registryID: UInt64 = 0
            guard devAddr != nil || IORegistryEntryGetRegistryEntryID(service, &registryID) == KERN_SUCCESS else { continue }
            let key = devAddr.map { "bt:\($0)" } ?? "hid:\(registryID)"
            let flags = props["BatteryStatusFlags"] as? Int
            let displayName = btName.flatMap { $0.isEmpty ? nil : $0 } ?? product
            let model = vendorID == 0x046D
                ? (props["ProductID"] as? Int).flatMap { LogitechReader.supportedPIDs[$0] }
                : nil
            seen[key] = AccessoryBattery(name: displayName, level: battery, charging: ((flags ?? 0) & 2) != 0,
                                         isApple: vendorID == 0x004C, updatedAt: Date(), chargingKnown: flags != nil,
                                         deviceID: key, bluetoothAddress: devAddr, logitechModel: model)
            if devAddr == addr { found = true }
        }

        let result = Array(seen.values).sorted { $0.name < $1.name }
        registerDisconnectNotifications()
        DispatchQueue.main.async { [weak self] in
            self?.onUpdate?(result)
        }
        return found
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        read()
    }
}
