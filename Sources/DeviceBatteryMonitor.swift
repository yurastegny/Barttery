import Foundation
import AppKit

class DeviceBatteryMonitor: ObservableObject {
    @Published var macBattery:    MacBattery?  = nil
    private(set) var macBatteryUpdatedAt: Date?
    @Published var macName:       String       = Host.current().localizedName ?? "Mac"
    @Published private(set) var phones: [PhoneBattery] = []
    @Published var padBattery:    Int?         = cachedBattery("pad")
    @Published var padCharging:   Bool         = false
    @Published var padName:       String       = UserDefaults.standard.string(forKey: "pad.lastName") ?? "iPad"
    @Published var watchBattery:  WatchBattery? = WatchBattery.cached()
    @Published var menuBarIcon:   NSImage      = renderPlugIcon()
    @Published var syncTimes:     [String: Date] = {
        let ud = UserDefaults.standard
        var times: [String: Date] = [:]
        for key in ["pad", "watch"] {
            if let t = ud.object(forKey: "\(key).lastSyncTime") as? Date,
               Date().timeIntervalSince(t) < DeviceRetention.timeout {
                times[key] = t
            }
        }
        return times
    }()

    @Published var airPodsBattery:   AirPodsBattery? = nil
    @Published var airPodsConnected: Bool = false
    @Published var airPodsName:      String = "AirPods"
    @Published var accessories:      [AccessoryBattery] = []

    private var macReader:          MacBatteryReader?
    private var ideviceReader:      IDeviceReader?
    private var airPodsReader:      AirPodsReader?
    private var accessoryReader:    AccessoryReader?
    private var bleReader:          BLEDeviceReader?
    private var logiReader:         LogitechReader?
    private var btHeadphonesReader: BTHeadphonesReader?
    private var refreshTimer:    Timer?
    private var staleTimer:      Timer?
    private var retryTimer:      Timer?

    // Separate buckets merged into `accessories` for display.
    private var appleAccessories: [AccessoryBattery] = []
    private var logiAccessories:  [AccessoryBattery] = []
    private var bleAccessories:   [AccessoryBattery] = []
    private var btHeadphones:     [AccessoryBattery] = []
    private var logiCache = LogitechBatteryCache()
    private var logiChargingCache = LogitechChargingCache()
    // BLE display identity → canonical Logitech name, populated via PnP ID reads.
    // Used to suppress a BLE entry only when LogitechReader has actual battery data.
    private var bleLogiMapping:   [String: String]   = [:]

    init() {
        appleAccessories = cachedAccessories()
        for accessory in appleAccessories {
            AppSettings.shared.migrateDeviceSettings(from: accessory.legacySettingsID, to: accessory.settingsID)
        }
        accessories = appleAccessories
        setupMac()
        setupIDevice()
        setupAirPods()
        setupAccessories()
        setupBLEDevices()
        setupLogitech()
        setupBTHeadphones()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: 90, repeats: true) { [weak self] _ in
            self?.refresh()
        }
        staleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.pruneStaleDevices()
        }
        // Timers don't fire during sleep, so Logitech/BLE/BT accessories can sit stale
        // for as long as the Mac was asleep. Force an immediate re-poll on wake.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
    }

    func refresh() {
        macReader?.readNow()
        accessoryReader?.readOnce()
        bleReader?.refresh()
        logiReader?.refresh()
        btHeadphonesReader?.readOnce()
        ideviceReader?.scanNow()
        pruneStaleDevices()
    }

    func onPopupOpen() {
        let openTime = Date()
        // Restart wedged bartbeat when either phone or Watch data looks stale.
        let phoneAge = phones.map(\.updatedAt).max().map { openTime.timeIntervalSince($0) }
        let watchAge = syncTimes[BatteryDevice.watch.rawValue].map { openTime.timeIntervalSince($0) }
        let needsKick = (phoneAge.map { $0 > 120 } ?? false) ||
            (watchAge.map { $0 > 120 } ?? (watchBattery != nil))
        if needsKick {
            ideviceReader?.forceReconnect()
        }
        refresh()
        var attempts = 0
        retryTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            attempts += 1
            if syncTimes.values.contains(where: { $0 > openTime }) || phones.contains(where: { $0.updatedAt > openTime }) {
                retryTimer?.invalidate()
                retryTimer = nil
            } else if attempts >= 12 {
                // A Mac-only setup never produces a new device reading; do not poll
                // every reader forever while the popup stays open.
                retryTimer?.invalidate()
                retryTimer = nil
            } else {
                refresh()
            }
        }
    }

    func onPopupClose() {
        retryTimer?.invalidate()
        retryTimer = nil
    }

    /// Hide every row whose last successful measurement is older than the
    /// retention window. The menu does not keep showing stale devices.
    private func pruneStaleDevices() {
        let timeout = DeviceRetention.timeout
        let now = Date()
        let cutoff = now.addingTimeInterval(-timeout)
        var changed = false
        func fresh(_ item: AccessoryBattery) -> Bool {
            guard let updatedAt = item.updatedAt else { return true }
            return updatedAt >= cutoff
        }

        let freshApple = appleAccessories.filter(fresh)
        if freshApple.count != appleAccessories.count { appleAccessories = freshApple; changed = true }
        let freshBLE = bleAccessories.filter(fresh)
        if freshBLE.count != bleAccessories.count { bleAccessories = freshBLE; changed = true }
        let freshBT = btHeadphones.filter(fresh)
        if freshBT.count != btHeadphones.count { btHeadphones = freshBT; changed = true }

        if let t = syncTimes[BatteryDevice.airPods.rawValue], now.timeIntervalSince(t) > timeout {
            airPodsBattery = nil
            airPodsConnected = false
            syncTimes.removeValue(forKey: BatteryDevice.airPods.rawValue)
            changed = true
        }
        if let t = syncTimes[BatteryDevice.pad.rawValue], now.timeIntervalSince(t) > timeout {
            padBattery = nil
            syncTimes.removeValue(forKey: BatteryDevice.pad.rawValue)
            changed = true
        }
        if let t = syncTimes[BatteryDevice.watch.rawValue], now.timeIntervalSince(t) > timeout {
            watchBattery = nil
            syncTimes.removeValue(forKey: BatteryDevice.watch.rawValue)
            changed = true
        }
        if changed { mergeAccessories() }
    }

    // MARK: - Setup

    private func setupMac() {
        let reader = MacBatteryReader()
        reader.onUpdate = { [weak self] battery in
            self?.macBatteryUpdatedAt = battery == nil ? nil : Date()
            self?.macBattery = battery
            self?.rebuildIcon()
            if let battery = battery {
                NotificationManager.shared.check(
                    device: .mac,
                    level: battery.level, charging: battery.state == .charging
                )
            }
        }
        reader.start()
        macReader = reader
    }

    func widgetID(for phone: PhoneBattery) -> String {
        ideviceReader?.widgetID(for: phone) ?? "phone"
    }

    private func setupIDevice() {

        let reader = IDeviceReader()

        reader.onPhoneUpdate = { [weak self] readings, updated in
            guard let self else { return }
            let oldNames = Set(phones.map(\.name))
            for phone in readings {
                AppSettings.shared.migrateDeviceSettings(from: widgetID(for: phone), to: phone.settingsID)
            }
            phones = readings
            if oldNames != Set(readings.map(\.name)) { mergeAccessories() }
            if let updated {
                NotificationManager.shared.check(device: .phone, level: updated.level, charging: updated.charging == true,
                                                 id: updated.settingsID, name: updated.name)
            }
        }

        reader.onPadUpdate = { [weak self] level, charging, name in
            DispatchQueue.main.async {
                self?.padBattery  = level
                self?.padCharging = charging ?? false
                if let name { self?.padName = name }
                if let level {
                    self?.syncTimes[BatteryDevice.pad.rawValue] = Date()
                    NotificationManager.shared.check(
                        device: .pad,
                        level: level, charging: charging == true
                    )
                } else {
                    self?.syncTimes.removeValue(forKey: BatteryDevice.pad.rawValue)
                }
            }
        }

        reader.onWatchUpdate = { [weak self] watch in
            DispatchQueue.main.async {
                self?.watchBattery = watch
                if let watch {
                    self?.syncTimes[BatteryDevice.watch.rawValue] = watch.updatedAt
                    NotificationManager.shared.check(
                        device: .watch,
                        level: watch.level, charging: watch.chargingKnown && watch.isCharging
                    )
                } else {
                    self?.syncTimes.removeValue(forKey: BatteryDevice.watch.rawValue)
                }
            }
        }

        ideviceReader = reader
        reader.start()
    }

    private func setupAirPods() {
        let reader = AirPodsReader()
        reader.onConnect = { [weak self] name in
            self?.airPodsName = name
        }
        reader.onUpdate = { [weak self, weak reader] battery in
            self?.airPodsBattery = battery
            self?.airPodsConnected = reader?.isConnected ?? false
            if let name = reader?.deviceName { self?.airPodsName = name }
            if battery != nil {
                self?.syncTimes[BatteryDevice.airPods.rawValue] = Date()
            }
            if let battery,
               let minLevel = [battery.left, battery.right].compactMap({ $0 }).min() {
                NotificationManager.shared.check(
                    device: .airPods,
                    level: minLevel, charging: battery.leftCharging || battery.rightCharging
                )
            }
            if let battery, let level = battery.case {
                NotificationManager.shared.check(device: .airPodsCase, level: level, charging: battery.caseCharging)
            }
        }
        reader.startMonitoring()
        airPodsReader = reader
    }

    private func setupAccessories() {
        let reader = AccessoryReader()
        reader.onUpdate = { [weak self] items in
            guard let self else { return }
            appleAccessories = items
            mergeAccessories()
            let cache = items.map { item in
                var entry: [String: Any] = ["name": item.name, "level": item.level]
                entry["deviceID"] = item.deviceID
                entry["bluetoothAddress"] = item.bluetoothAddress
                return entry
            }
            UserDefaults.standard.set(cache, forKey: "accessories.last")
            UserDefaults.standard.set(Date(), forKey: "accessories.lastSyncTime")
            for item in items {
                syncTimes[item.batteryDevice.rawValue] = Date()
                AppSettings.shared.migrateDeviceSettings(from: item.legacySettingsID, to: item.settingsID)
                NotificationManager.shared.check(device: item.batteryDevice, level: item.level,
                                                 charging: item.chargingKnown && item.charging,
                                                 id: item.settingsID, name: item.name)
            }
        }
        reader.startMonitoring()
        accessoryReader = reader
    }

    private func setupBLEDevices() {
        let reader = BLEDeviceReader()
        reader.onUpdate = { [weak self] items in
            guard let self else { return }
            bleAccessories = items
            mergeAccessories()
            let logiCanonical = Set(logiAccessories.map { $0.name })
            for item in items {
                let canonical = bleLogiMapping[item.displayID] ?? LogitechReader.canonicalName(for: item.name) ?? item.name
                logiReader?.hintLevel(item.level, forDevice: canonical)
                guard !logiCanonical.contains(canonical) else { continue }
                syncTimes[item.batteryDevice.rawValue] = Date()
                AppSettings.shared.migrateDeviceSettings(from: item.legacySettingsID, to: item.settingsID)
                NotificationManager.shared.check(device: item.batteryDevice, level: item.level,
                                                 charging: item.chargingKnown && item.charging,
                                                 id: item.settingsID, name: item.name)
            }
        }
        reader.onLogiConfirmed = { [weak self] bleID, pid in
            guard let self else { return }
            if let canonical = LogitechReader.supportedPIDs[pid] {
                bleLogiMapping[bleID] = canonical
                mergeAccessories()
            }
        }
        reader.startMonitoring()
        bleReader = reader
    }

    private func setupLogitech() {
        let reader = LogitechReader()
        reader.onDevicesFound = { [weak self] names in
            guard let self else { return }
            // Drop cached data for devices that are no longer visible in IOKit.
            logiCache.retainVisible(names)
            logiChargingCache.retainVisible(names)
            mergeAccessories()
        }
        reader.onChargingUpdate = { [weak self] readings in
            guard let self else { return }
            logiChargingCache.record(readings)
            mergeAccessories()
        }
        reader.onUpdate = { [weak self] items in
            guard let self else { return }
            logiCache.record(items)
            mergeAccessories()
            for item in items {
                syncTimes[item.batteryDevice.rawValue] = Date()
                AppSettings.shared.migrateDeviceSettings(from: item.legacySettingsID, to: item.settingsID)
                NotificationManager.shared.check(device: item.batteryDevice, level: item.level,
                                                 charging: item.chargingKnown && item.charging,
                                                 id: item.settingsID, name: item.name)
            }
        }
        reader.startMonitoring()
        logiReader = reader
    }

    private func setupBTHeadphones() {
        let reader = BTHeadphonesReader()
        reader.onUpdate = { [weak self] items in
            guard let self else { return }
            btHeadphones = items
            mergeAccessories()
            for item in items {
                syncTimes[item.batteryDevice.rawValue] = Date()
                AppSettings.shared.migrateDeviceSettings(from: item.legacySettingsID, to: item.settingsID)
                NotificationManager.shared.check(device: item.batteryDevice, level: item.level,
                                                 charging: item.chargingKnown && item.charging,
                                                 id: item.settingsID, name: item.name)
            }
        }
        reader.startMonitoring()
        btHeadphonesReader = reader
    }

    private func mergeAccessories() {
        logiAccessories = logiCache.current()
        let ownedNames = Set(phones.map(\.name) + [padName])
        let cutoff = Date().addingTimeInterval(-DeviceRetention.timeout)
        func usable(_ item: AccessoryBattery) -> Bool {
            guard let updatedAt = item.updatedAt else { return true }
            return updatedAt >= cutoff
        }
        func model(_ item: AccessoryBattery) -> String? {
            item.logitechModel ?? bleLogiMapping[item.displayID] ?? LogitechReader.canonicalName(for: item.name)
        }
        let sources = [appleAccessories, bleAccessories, btHeadphones].map {
            $0.filter { !ownedNames.contains($0.name) && usable($0) }
        }
        accessories = Self.mergeAccessoryReadings(preferred: logiAccessories, fallbacks: sources, model: model).map { item in
            let canonical = model(item) ?? item.name
            return logiChargingCache.applying(to: item, canonicalName: canonical)
        }.sorted { $0.name < $1.name }
    }

    static func mergeAccessoryReadings(preferred: [AccessoryBattery], fallbacks: [[AccessoryBattery]],
                                       model: (AccessoryBattery) -> String?) -> [AccessoryBattery] {
        let preferredModels = Set(preferred.map(\.name))
        // HID++ currently identifies devices by model. Only use that fallback
        // match if no source reports multiple devices of the model or distinct addresses.
        var ambiguous = Set<String>()
        var addressesByModel: [String: Set<String>] = [:]
        for source in fallbacks {
            let grouped = Dictionary(grouping: source.compactMap { item in model(item).map { ($0, item) } },
                                     by: { $0.0 })
            for (key, entries) in grouped {
                if entries.count > 1 { ambiguous.insert(key) }
                addressesByModel[key, default: []].formUnion(entries.compactMap { $0.1.bluetoothAddress })
            }
        }
        var seen = Set(preferred.map(\.displayID))
        return preferred + fallbacks.flatMap { $0 }.filter { item in
            if let key = model(item), preferredModels.contains(key), !ambiguous.contains(key),
               addressesByModel[key, default: []].count <= 1 { return false }
            return seen.insert(item.displayID).inserted
        }
    }

    // MARK: - Icon

    private func rebuildIcon() {
        guard let mac = macBattery else {
            menuBarIcon = renderPlugIcon()
            return
        }
        menuBarIcon = renderBatteryIcon(level: mac.level, state: mac.state)
    }
}

private func cachedBattery(_ device: String) -> Int? {
    let ud = UserDefaults.standard
    guard let t = ud.object(forKey: "\(device).lastSyncTime") as? Date,
          Date().timeIntervalSince(t) < DeviceRetention.timeout else { return nil }
    return ud.object(forKey: "\(device).lastBattery") as? Int
}

private func cachedAccessories() -> [AccessoryBattery] {
    let ud = UserDefaults.standard
    guard let t = ud.object(forKey: "accessories.lastSyncTime") as? Date,
          Date().timeIntervalSince(t) < DeviceRetention.timeout,
          let cached = ud.array(forKey: "accessories.last") as? [[String: Any]]
    else { return [] }

    return cached.compactMap {
        guard let name = $0["name"] as? String,
              let level = $0["level"] as? Int
        else { return nil }
        return AccessoryBattery(name: name, level: level, charging: false, updatedAt: t, chargingKnown: false,
                                deviceID: $0["deviceID"] as? String, bluetoothAddress: $0["bluetoothAddress"] as? String)
    }
}
