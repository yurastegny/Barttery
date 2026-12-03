import CoreBluetooth
import CoreAudio
import Foundation
import IOBluetooth
import OSLog

struct AirPodsBattery {
    let left:  Int?   // 0-100, nil = not visible (in case / unavailable)
    let right: Int?
    let `case`: Int?
    let leftCharging:  Bool
    let rightCharging: Bool
    let caseCharging:  Bool

    func isEqual(to other: AirPodsBattery?) -> Bool {
        guard let other else { return false }
        return left == other.left && right == other.right && self.case == other.case
            && leftCharging == other.leftCharging && rightCharging == other.rightCharging
            && caseCharging == other.caseCharging
    }
}

// Reads AirPods battery via BLE Proximity Pairing advertisements (Apple proprietary).
//
// Case visibility rule (derived from charging-bits field):
//   chargingBits == 0xF  →  case not connected (pods in ears)  →  show pods, hide case
//   chargingBits != 0xF  →  case connected (pods in case)      →  show case, hide pods
//
// Keep the last reading when the lid closes or the AirPods disconnect.
//
// Battery levels: plist written by audioaccessoryd (1 % precision) with BLE nibbles as fallback.
class AirPodsReader: NSObject, CBCentralManagerDelegate {
    var onUpdate: ((AirPodsBattery?) -> Void)?
    var onConnect: ((String) -> Void)?

    private var central: CBCentralManager?
    private var syncTimer: Timer?
    private var plistLevels: PlistLevels?
    private var lastBattery: AirPodsBattery?
    private var lastPublishedAt = Date.distantPast
    private var lastBatteryAt = Date.distantPast
    private var lastPlistReadingAt = Date.distantPast
    private var lastDataAt = Date.distantPast
    private static let caseLogger = Logger(subsystem: "me.yura.barttery", category: "AirPodsCase")
    private var lastCaseDiagnostic: String?
    private var lastCaseDiagnosticAt = Date.distantPast
    private var connectedCache = false
    private var connectedCacheAt = Date.distantPast

    private struct PlistLevels {
        let left: Int?
        let right: Int?
        let cas: Int?
    }

    private struct PlistReading {
        let levels: PlistLevels
        let updatedAt: Date
    }

    func startMonitoring() {
        refreshPlist()
        watchPlist()
        central = CBCentralManager(delegate: self, queue: .main)
        IOBluetoothDevice.register(forConnectNotifications: self, selector: #selector(bluetoothDeviceConnected(_:device:)))
        syncTimer = Timer.scheduledTimer(withTimeInterval: 180, repeats: true) { [weak self] _ in
            self?.refreshPlist()
        }
    }

    @objc private func bluetoothDeviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        guard let name = device.name, name.lowercased().contains("airpod") else { return }
        DispatchQueue.main.async { [weak self] in
            self?.connectedCache = true
            self?.connectedCacheAt = Date()
            self?.onConnect?(name)
            self?.refreshPlist()
        }
    }

    // MARK: - CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: true
        ])
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        guard RSSI.intValue > -70 else { return }

        guard let mfr = advertisementData[CBAdvertisementDataManufacturerDataKey] as? Data,
              mfr.count >= 10,
              mfr[0] == 0x4C, mfr[1] == 0x00,
              mfr[2] == 0x07
        else { return }

        logCaseObservation(mfr)
        guard !Self.isLidClosed(mfr) else { return }
        handleAdvertisement(mfr)
    }

    // Local opt-in diagnostics. These are packet flags, not proof of which
    // paired unit sent the advertisement or where each earbud is.
    private func logCaseObservation(_ data: Data) {
        guard ProcessInfo.processInfo.environment["BARTTERY_AIRPODS_CASE_DIAGNOSTICS"] == "1",
              data.count >= 29, data[3] == 0x19, data[6] == 0x20,
              data[5] == 0x14 || data[5] == 0x24 else { return }
        let status = data[7]
        let lid = data[10]
        let observation = "status=\(String(format: "%02X", status)) lid=\(String(format: "%02X", lid)) closed=\(lid & 0x08 != 0) bothInCaseFlag=\(status & 0x04 != 0) oneInCaseFlag=\(status & 0x10 != 0) broadcasterInCaseFlag=\(status & 0x40 != 0) output=\(Self.defaultOutputKind())"
        let now = Date()
        guard observation != lastCaseDiagnostic || now.timeIntervalSince(lastCaseDiagnosticAt) >= 10 else { return }
        lastCaseDiagnostic = observation
        lastCaseDiagnosticAt = now
        Self.caseLogger.notice("\(observation, privacy: .public)")
    }

    private static func defaultOutputKind() -> String {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain
        )
        var device = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return "unknown" }
        address.mSelector = kAudioDevicePropertyTransportType
        var transport: UInt32 = 0
        size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return "unknown" }
        switch transport {
        case kAudioDeviceTransportTypeBuiltIn: return "built-in"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        default: return "other"
        }
    }

    private func handleAdvertisement(_ mfr: Data) {
        guard connectedForAdvertisements else { return }

        let status       = mfr[7]
        let flip         = (status & 0x20) != 0
        let pods         = mfr[8]
        let caseData     = mfr[9]

        let podHi        = Int((pods >> 4) & 0x0F)
        let podLo        = Int(pods & 0x0F)
        let caseV        = Int((caseData >> 4) & 0x0F)
        let chargingBits = Int(caseData & 0x0F)

        let leftRaw  = flip ? podHi : podLo
        let rightRaw = flip ? podLo : podHi

        // chargingBits == 0xF → case not connected → pods are in ears
        let inCase = chargingBits != 0xF

        let leftBat:  Int?
        let rightBat: Int?
        let caseBat:  Int?

        // When inCase: show pods + case; when in ears: show pods only, hide case
        leftBat  = plistLevels?.left  ?? (leftRaw  < 0xF ? min(leftRaw  * 10, 100) : nil)
        rightBat = plistLevels?.right ?? (rightRaw < 0xF ? min(rightRaw * 10, 100) : nil)
        caseBat  = inCase ? (plistLevels?.cas ?? (caseV < 0xF ? min(caseV * 10, 100) : nil)) : nil

        guard leftBat != nil || rightBat != nil || caseBat != nil else { return }

        let validCharging = chargingBits < 0xF
        // flip alternates between packets as the primary pod switches, making per-pod
        // charging bits jump L↔R. Both pods charge together in the case anyway,
        // so show charging on both whenever either pod-charging bit is set.
        let anyPodCharging = validCharging && (chargingBits & 0x03) != 0
        let leftCharging  = anyPodCharging
        let rightCharging = anyPodCharging
        // The case flag in the advertisement is also set while the case is
        // charging the earbuds, not only while the case itself is on power.
        // Showing a bolt for it produced a false "case is charging" indicator.
        let caseCharging  = false

        let battery = AirPodsBattery(
            left: leftBat, right: rightBat, case: caseBat,
            leftCharging: leftCharging, rightCharging: rightCharging, caseCharging: caseCharging
        )
        let now = Date()
        lastBatteryAt = now
        lastDataAt = now
        // Refresh an unchanged reading only when a real advertisement arrives.
        guard !battery.isEqual(to: lastBattery) || now.timeIntervalSince(lastPublishedAt) >= 180 else { return }
        lastBattery = battery
        lastPublishedAt = now
        onUpdate?(battery)
    }

    // MARK: - Lid closed detection

    // Proximity-pairing message layout (company ID stripped by CoreBluetooth):
    // [2] type 0x07, [3] length 0x19, [10] lid flags. Bit 3 means the lid is closed.
    // Parse the bytes directly instead of asking AudioAccessoryServices: on macOS 27
    // its payload class (AAProximityPairingPayload) no longer exposes `lidClosed`,
    // and the KVC call raised an uncaught NSUnknownKeyException that killed the app
    // as soon as a nearby Apple device advertised.
    static func isLidClosed(_ mfr: Data) -> Bool {
        guard mfr.count >= 11, mfr[2] == 0x07, mfr[3] == 0x19 else { return false }
        return (mfr[10] & 0x08) != 0
    }

    // MARK: - Plist (high-precision battery from audioaccessoryd)

    private let prefPath = NSHomeDirectory() + "/Library/Preferences/com.apple.AudioAccessory.plist"
    private var fileWatcher: DispatchSourceFileSystemObject?
    // If plist hasn't been modified in 30 min, treat as stale and fall back to BLE.
    // Prevents pre-macOS-update cached values from overriding live BLE data.
    private let staleTimeout: TimeInterval = 1800

    private func watchPlist() {
        let fd = open(prefPath, O_RDONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
        src.setEventHandler { [weak self] in
            self?.refreshPlist()
            // File was atomically replaced — fd is now stale, re-open watcher on new inode
            self?.fileWatcher?.cancel()
            self?.fileWatcher = nil
            self?.watchPlist()
        }
        src.setCancelHandler { close(fd) }
        src.resume()
        fileWatcher = src
    }

    private func refreshPlist() {
        // Staleness guard: if the file hasn't been touched recently, BLE data is more accurate
        if let attrs = try? FileManager.default.attributesOfItem(atPath: prefPath),
           let mod = attrs[.modificationDate] as? Date,
           Date().timeIntervalSince(mod) > staleTimeout {
            plistLevels = nil
            return
        }

        guard let prefs = NSDictionary(contentsOfFile: prefPath) else {
            plistLevels = nil; return
        }
        // Try V3 key first (macOS 26+), fall back to V2
        let outerData = (prefs["lastSeenBatteryInfosV3"] as? Data)
                     ?? (prefs["lastSeenBatteryInfosV2"] as? Data)
        guard let outerData else { plistLevels = nil; return }

        // The archive may contain multiple entries for the same physical device (one per
        // connection session). Parse $objects directly to find the one with the highest
        // lstS (CFAbsoluteTime last-seen), then read btyl (battery level 0–1) from it.
        // Field names: bale=left, bari=right, baca=case (ba+le/ri/ca abbreviations).
        if let reading = plistLevelsFromArchive(outerData) {
            plistLevels = reading.levels
            publishPlistReading(reading)
            return
        }

        plistLevels = nil
    }

    /// audioaccessoryd refreshes the plist even when AirPods stop advertising
    /// over BLE. Publish a newly timestamped reading so the menu does not show
    /// an old update time while macOS has fresh battery data.
    private func publishPlistReading(_ reading: PlistReading) {
        guard reading.updatedAt > lastPlistReadingAt,
              reading.updatedAt > lastDataAt,
              Date().timeIntervalSince(reading.updatedAt) <= staleTimeout else { return }
        lastPlistReadingAt = reading.updatedAt
        lastDataAt = reading.updatedAt

        let chargingFresh = Date().timeIntervalSince(lastBatteryAt) < 60
        let base = chargingFresh ? lastBattery : nil
        let battery = AirPodsBattery(
            left: reading.levels.left ?? base?.left,
            right: reading.levels.right ?? base?.right,
            case: reading.levels.cas ?? base?.case,
            leftCharging: base?.leftCharging ?? false,
            rightCharging: base?.rightCharging ?? false,
            caseCharging: false
        )
        guard battery.left != nil || battery.right != nil || battery.case != nil else { return }
        lastBattery = battery
        lastPublishedAt = Date()
        onUpdate?(battery)
    }

    private func plistLevelsFromArchive(_ data: Data) -> PlistReading? {
        guard let archive = try? PropertyListSerialization.propertyList(
                from: data, options: [], format: nil) as? NSDictionary,
              let objects = archive["$objects"] as? NSArray
        else { return nil }

        // CFKeyedArchiverUID description: "<CFKeyedArchiverUID 0x...>{value = N}"
        func uidIndex(_ v: Any?) -> Int? {
            guard let obj = v as? NSObject else { return nil }
            let desc = obj.description
            guard let s = desc.range(of: "{value = "),
                  let e = desc.range(of: "}", range: s.upperBound..<desc.endIndex)
            else { return nil }
            return Int(String(desc[s.upperBound..<e.lowerBound]).trimmingCharacters(in: .whitespaces))
        }
        func resolveObj(_ v: Any?) -> NSDictionary? {
            guard let idx = uidIndex(v), idx > 0, idx < objects.count else { return nil }
            return objects[idx] as? NSDictionary
        }
        func className(_ d: NSDictionary) -> String? {
            resolveObj(d["$class"])?["$classname"] as? String
        }

        var bestLstS: Double = 0
        var bestLevels: PlistLevels?

        for obj in objects {
            guard let d = obj as? NSDictionary,
                  className(d) == "AADeviceBatteryInfo"
            else { continue }

            var maxLstS: Double = 0
            var lv = [String: Double]()
            for field in ["bale", "bari", "baca"] {
                guard let bat = resolveObj(d[field]) else { continue }
                if let t = bat["lstS"] as? Double { maxLstS = max(maxLstS, t) }
                if let l = bat["btyl"] as? Double { lv[field] = l }
            }
            guard maxLstS > bestLstS else { continue }
            bestLstS = maxLstS

            func level(_ f: String) -> Int? {
                guard let v = lv[f], v > 0 else { return nil }
                return Int(ceil(v * 100)).clamped(to: 1...100)
            }
            bestLevels = PlistLevels(left: level("bale"), right: level("bari"), cas: level("baca"))
        }

        guard let levels = bestLevels, bestLstS > 0 else { return nil }
        return PlistReading(levels: levels,
                            updatedAt: Date(timeIntervalSinceReferenceDate: bestLstS))
    }

    // MARK: - Bluetooth connect / disconnect

    var isConnected:  Bool    { btDevice()?.isConnected() ?? false }
    var deviceName:   String? { btDevice()?.name }

    /// Proximity advertisements can arrive many times per second; querying
    /// pairedDevices()/blued on every packet is expensive on the main thread.
    private var connectedForAdvertisements: Bool {
        let now = Date()
        if now.timeIntervalSince(connectedCacheAt) >= 5 {
            connectedCache = isConnected
            connectedCacheAt = now
        }
        return connectedCache
    }

    func connect()    { btDevice()?.openConnection()  }
    func disconnect() { btDevice()?.closeConnection() }

    private func btDevice() -> IOBluetoothDevice? {
        (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice])?.first {
            $0.name?.lowercased().contains("airpod") == true
        }
    }
}

private extension Comparable {
    func clamped(to r: ClosedRange<Self>) -> Self {
        min(max(self, r.lowerBound), r.upperBound)
    }
}
