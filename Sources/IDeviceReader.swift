import Foundation
import AppKit

struct WatchBattery {
    let name: String
    let level: Int
    let isCharging: Bool
    var chargingKnown: Bool = true
    var updatedAt: Date = Date()
}

struct PhoneBattery: Codable, Identifiable {
    var settingsID: String { id.isEmpty ? "phone" : "phone.\(id)" }
    let id: String
    let name: String
    let level: Int
    let charging: Bool?
    let updatedAt: Date
}

private struct LocalDevice {
    let udid: String
    let name: String
    let isPad: Bool
}

// Reads iPhone/iPad battery via bartbeat (legacy libimobiledevice transport)
// plus mobilebeat (Apple CoreDevice/RemotePairing transport), and Apple Watch
// battery via bartbeat/comptest when the paired iPhone transport supports it.
class IDeviceReader: NSObject {
    var onPhoneUpdate: (([PhoneBattery], PhoneBattery?) -> Void)?
    var onPadUpdate:   ((Int?, Bool?, String?) -> Void)?
    var onWatchUpdate: ((WatchBattery?) -> Void)?

    private var binDir = ""
    private var bartbeat: Process?
    private var mobilebeat: Process?
    private var wifiwatch: Process?
    private var wifiwatchUDID: String?
    private var isQueryingWatch = false
    private var staleTimer: Timer?
    private let defaults: UserDefaults
    private(set) var phones: [PhoneBattery] = []
    private var lastPhoneSuccess: Date?
    private var legacyPhone: PhoneBattery?
    private var lastPadSuccess:   Date?
    private var lastWatchSuccess: Date?
    private var phoneUDID: String?
    private var watchPhoneUDID: String?
    private var lastBartbeatOutput: Date?
    private var lastBartbeatRestart: Date?
    private var bartbeatRelaunchDelay: TimeInterval = 5
    private var mobilebeatRelaunchDelay: TimeInterval = 5
    private var wifiwatchRelaunchDelay: TimeInterval = 5
    private var watchChargingState: WatchChargingState

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        watchChargingState = WatchChargingState(
            observation: WatchChargingObservation.cached(from: defaults),
            lastReading: WatchBattery.cached(from: defaults)
        )
        super.init()
        phoneUDID = defaults.string(forKey: "phone.lastUDID")
        watchPhoneUDID = phoneUDID
        if let data = defaults.data(forKey: "phone.readings"),
           let cached = try? PropertyListDecoder().decode([PhoneBattery].self, from: data) {
            phones = cached.filter { Date().timeIntervalSince($0.updatedAt) < DeviceRetention.timeout }
            lastPhoneSuccess = cached.map(\.updatedAt).max()
        } else if let time = defaults.object(forKey: "phone.lastSyncTime") as? Date,
                  let level = defaults.object(forKey: "phone.lastBattery") as? Int {
            lastPhoneSuccess = time
            if Date().timeIntervalSince(time) < DeviceRetention.timeout {
                let reading = PhoneBattery(id: phoneUDID?.lowercased() ?? "", name: defaults.string(forKey: "phone.lastName") ?? "iPhone",
                                           level: level, charging: nil, updatedAt: time)
                if phoneUDID == nil { legacyPhone = reading }
                else { phones = [reading] }
            }
        }
    }

    func widgetID(for phone: PhoneBattery) -> String {
        phone.id.isEmpty || phone.id == phoneUDID?.lowercased() ? "phone" : "phone.\(phone.id)"
    }

    func start() {
        onPhoneUpdate?(phones + (legacyPhone.map { [$0] } ?? []), nil)
        guard let resURL = Bundle.main.resourceURL else { return }
        binDir = resURL.path
        launchBartbeat()
        launchMobilebeat()
        launchWifiwatch()
        // Seed success timestamps from UserDefaults so the stale check works for
        // values restored from cache before any live bartbeat update arrives.
        let ud = defaults
        if let t = ud.object(forKey: "pad.lastSyncTime") as? Date   { lastPadSuccess = t }
        if let t = ud.object(forKey: "watch.lastSyncTime") as? Date { lastWatchSuccess = t }
        staleTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            self?.checkStale()
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(onWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        scanNow()
    }

    @objc private func onWake() {
        lastBartbeatRestart = nil  // bypass cooldown on wake
        restartBartbeat()
    }

    /// Re-query Watch via comptest. Phone/pad come from bartbeat's own poll loop.
    func scanNow() {
        guard !isQueryingWatch else { return }
        isQueryingWatch = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            defer { DispatchQueue.main.async { [weak self] in self?.isQueryingWatch = false } }
            guard let self else { return }
            let devices = self.discoverLocalNetworkDevices()
            if !devices.isEmpty {
                // On macOS 27 MobileDevice no longer reports Wi-Fi devices to
                // AMDeviceNotificationSubscribe. CoreDevice still knows them, and
                // classic Wi-Fi lockdown can read their battery directly.
                self.reconcilePrimaryPhone(devices)
                for device in devices { self.pollPhoneOverWiFi(device) }
            } else if let udid = self.watchPhoneUDID ?? self.phoneUDID {
                self.queryWatch(udid: udid)
            }
        }
    }

    private func reconcilePrimaryPhone(_ devices: [LocalDevice]) {
        let phones = devices.filter { !$0.isPad }
        guard !phones.isEmpty else { return }
        let current = (watchPhoneUDID ?? phoneUDID)?.lowercased()
        let chosen = phones.first { $0.udid.lowercased() == current } ?? phones[0]
        guard chosen.udid.lowercased() != current else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // Keep phoneUDID (and therefore widget/device IDs) stable; only the
            // background Watch reader needs to follow the available phone.
            self.watchPhoneUDID = chosen.udid.lowercased()
            self.launchWifiwatch()
        }
    }

    private func pollPhoneOverWiFi(_ device: LocalDevice) {
        let output = run("wifiwatch", [device.udid, "--phone"], timeout: 25)
        for line in output.components(separatedBy: "\n") where line.hasPrefix("{") {
            handleJSON(line)
        }
    }

    /// CoreDevice still knows Wi-Fi devices on macOS 27, while MobileDevice
    /// notification subscriptions no longer report them. `devicectl` is a
    /// system tool on 27; on older systems this simply returns no devices.
    private func discoverLocalNetworkDevices() -> [LocalDevice] {
        let tool = "/usr/bin/devicectl"
        guard FileManager.default.isExecutableFile(atPath: tool) else { return [] }
        let temp = (NSTemporaryDirectory() as NSString)
            .appendingPathComponent("barttery-devices-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(atPath: temp) }
        _ = runProcess(tool, ["list", "devices", "--json-output", temp], timeout: 20)
        guard let data = FileManager.default.contents(atPath: temp),
              let object = try? JSONSerialization.jsonObject(with: data),
              let root = object as? [String: Any],
              let result = root["result"] as? [String: Any],
              let list = result["devices"] as? [[String: Any]] else { return [] }

        var seen = Set<String>()
        var devices: [LocalDevice] = []
        for entry in list {
            guard let connection = entry["connectionProperties"] as? [String: Any],
                  connection["transportType"] as? String == "localNetwork",
                  connection["pairingState"] as? String == "paired",
                  let hardware = entry["hardwareProperties"] as? [String: Any],
                  let udid = hardware["udid"] as? String,
                  !udid.isEmpty,
                  seen.insert(udid.lowercased()).inserted else { continue }
            let properties = entry["deviceProperties"] as? [String: Any]
            let name = properties?["name"] as? String ?? "Device"
            let product = hardware["productType"] as? String ?? ""
            devices.append(LocalDevice(
                udid: udid,
                name: name,
                isPad: product.hasPrefix("iPad") || name.localizedCaseInsensitiveContains("ipad")
            ))
        }
        return devices
    }

    /// Kill and relaunch bartbeat, then re-query Watch. Used on popup open / wake.
    func forceReconnect() {
        lastBartbeatRestart = nil
        restartBartbeat()
        scanNow()
    }

    private func scheduleBartbeatRelaunch() {
        let delay = bartbeatRelaunchDelay
        bartbeatRelaunchDelay = min(60, bartbeatRelaunchDelay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.launchBartbeat()
        }
    }

    private func scheduleMobilebeatRelaunch() {
        let delay = mobilebeatRelaunchDelay
        mobilebeatRelaunchDelay = min(60, mobilebeatRelaunchDelay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.launchMobilebeat()
        }
    }

    private func scheduleWifiwatchRelaunch() {
        let delay = wifiwatchRelaunchDelay
        wifiwatchRelaunchDelay = min(60, wifiwatchRelaunchDelay * 2)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.launchWifiwatch()
        }
    }

    // MARK: - bartbeat process

    private func launchBartbeat() {
        if let proc = bartbeat, proc.isRunning { return }
        let path = (binDir as NSString).appendingPathComponent("bartbeat")
        guard FileManager.default.fileExists(atPath: path) else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)

        let outPipe = Pipe()
        let errPipe = Pipe()
        let inPipe  = Pipe()   // kept open so bartbeat's stdin doesn't get EOF
        proc.standardOutput = outPipe
        proc.standardInput  = inPipe
        proc.standardError  = errPipe

        var lineBuf = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let chunk = String(data: h.availableData, encoding: .utf8) else { return }
            lineBuf += chunk
            while let nl = lineBuf.firstIndex(of: "\n") {
                let line = String(lineBuf[lineBuf.startIndex..<nl])
                lineBuf.removeSubrange(lineBuf.startIndex...nl)
                if !line.isEmpty { self?.handle(line: line) }
            }
        }
        // Drain stderr so bartbeat's debug logging never fills the pipe buffer and
        // blocks its writer thread — an unread pipe is a classic way to wedge it.
        errPipe.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }

        proc.terminationHandler = { [weak self] _ in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in self?.scheduleBartbeatRelaunch() }
        }

        do {
            try proc.run()
        } catch {
            scheduleBartbeatRelaunch()
            return
        }
        bartbeat = proc
    }

    /// Apple's MobileDevice.framework sees modern CoreDevice/RemotePairing
    /// devices that libimobiledevice cannot discover over Wi-Fi.
    private func launchMobilebeat() {
        if let proc = mobilebeat, proc.isRunning { return }
        let path = (binDir as NSString).appendingPathComponent("mobilebeat")
        guard FileManager.default.fileExists(atPath: path) else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        proc.standardInput = inPipe

        var lineBuf = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let chunk = String(data: h.availableData, encoding: .utf8) else { return }
            lineBuf += chunk
            while let nl = lineBuf.firstIndex(of: "\n") {
                let line = String(lineBuf[lineBuf.startIndex..<nl])
                lineBuf.removeSubrange(lineBuf.startIndex...nl)
                // Do not touch lastBartbeatOutput here: mobilebeat staying alive must
                // not hide a wedged bartbeat from the silence watchdog.
                if !line.isEmpty {
                    DispatchQueue.main.async { [weak self] in self?.mobilebeatRelaunchDelay = 5 }
                    self?.handleJSON(line)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }
        proc.terminationHandler = { [weak self] _ in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in self?.scheduleMobilebeatRelaunch() }
        }
        do {
            try proc.run()
        } catch {
            scheduleMobilebeatRelaunch()
            return
        }
        mobilebeat = proc
    }

    /// Reads the paired Watch over classic Wi-Fi lockdown, falling back to live
    /// power-source events when the iPhone refuses companion_proxy requests.
    private func launchWifiwatch() {
        guard let udid = watchPhoneUDID ?? phoneUDID,
              !udid.isEmpty else { return }

        if let proc = wifiwatch, proc.isRunning {
            if wifiwatchUDID == udid { return }
            proc.terminate()
            wifiwatch = nil
        }

        let path = (binDir as NSString).appendingPathComponent("wifiwatch")
        guard FileManager.default.fileExists(atPath: path) else { return }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = [udid]

        let outPipe = Pipe(), errPipe = Pipe(), inPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError  = errPipe
        proc.standardInput  = inPipe

        var lineBuf = ""
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            guard let chunk = String(data: h.availableData, encoding: .utf8), !chunk.isEmpty else { return }
            lineBuf += chunk
            while let nl = lineBuf.firstIndex(of: "\n") {
                let line = String(lineBuf[lineBuf.startIndex..<nl])
                lineBuf.removeSubrange(lineBuf.startIndex...nl)
                if !line.isEmpty {
                    DispatchQueue.main.async { [weak self] in self?.wifiwatchRelaunchDelay = 5 }
                    self?.handleJSON(line)
                }
            }
        }
        errPipe.fileHandleForReading.readabilityHandler = { h in _ = h.availableData }

        proc.terminationHandler = { [weak self] _ in
            outPipe.fileHandleForReading.readabilityHandler = nil
            errPipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in self?.scheduleWifiwatchRelaunch() }
        }

        do {
            try proc.run()
        } catch {
            scheduleWifiwatchRelaunch()
            return
        }
        wifiwatch = proc
        wifiwatchUDID = udid
    }

    private func handle(line: String) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handle(line: line) }
            return
        }
        lastBartbeatOutput = Date()
        bartbeatRelaunchDelay = 5
        handleJSON(line)
    }

    func handleJSON(_ line: String) {
        // All helpers can emit concurrently. Reconcile Watch state in one order
        // on the main queue, not concurrently from several pipe callbacks.
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleJSON(line) }
            return
        }
        guard let data = line.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {

        case "watch-stream":
            watchChargingState.streamHeartbeat(at: Date())

        case "phone":
            guard let udid = json["udid"] as? String, !udid.isEmpty,
                  let level = json["level"] as? Int, (0...100).contains(level) else { return }
            let id = udid.lowercased()
            selectWatchPhoneIfNeeded(udid)
            let previous = phones.first { $0.id == id }
            let name = (json["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? previous?.name ?? legacyPhone?.name ?? "iPhone"
            let now = Date()
            let reading = PhoneBattery(id: id, name: name,
                                       level: level, charging: json["charging"] as? Bool, updatedAt: now)
            if let index = phones.firstIndex(where: { $0.id == id }) {
                phones[index] = reading
            } else {
                phones.append(reading)
            }
            legacyPhone = nil
            lastPhoneSuccess = now
            if let data = try? PropertyListEncoder().encode(phones) {
                defaults.set(data, forKey: "phone.readings")
            }
            onPhoneUpdate?(phones, reading)

        case "pad":
            let level    = json["level"] as? Int
            let charging = json["charging"] as? Bool ?? false
            let name     = json["name"] as? String
            lastPadSuccess = Date()
            if let level {
                defaults.set(level, forKey: "pad.lastBattery")
                defaults.set(Date(), forKey: "pad.lastSyncTime")
                if let name, !name.isEmpty { defaults.set(name, forKey: "pad.lastName") }
            }
            DispatchQueue.main.async { [weak self] in self?.onPadUpdate?(level, charging, name) }

        case "connected":
            if json["device_type"] as? String == "phone", let udid = json["udid"] as? String {
                selectWatchPhoneIfNeeded(udid)
            }

        case "watch":
            guard let level = json["level"] as? Int, (0...100).contains(level) else { return }
            let reportedCharging = json["charging"] as? Bool
            let isPowerEvent = json["source"] as? String == "wifi-power-event"
            let now = Date()
            let reading = WatchBattery(
                name: json["name"] as? String ?? defaults.string(forKey: "watch.lastName") ?? "Apple Watch",
                level: level, isCharging: reportedCharging ?? false, updatedAt: now
            )
            if let watch = watchChargingState.receive(reading, powerEvent: isPowerEvent,
                                                      reportedCharging: reportedCharging, at: now) {
                if isPowerEvent, let observation = watchChargingState.observation {
                    defaults.set(observation.charging, forKey: "watch.lastPowerEventCharging")
                    defaults.set(observation.observedAt, forKey: "watch.lastPowerEventDate")
                }
                publishWatch(watch)
            }

        case "disconnected":
            break   // keep showing last known values

        default: break
        }
    }

    // Keep the Watch fallback on the same phone as other phones report in.
    private func selectWatchPhoneIfNeeded(_ udid: String) {
        guard phoneUDID == nil, !udid.isEmpty else { return }
        phoneUDID = udid
        if watchPhoneUDID == nil { watchPhoneUDID = udid }
        defaults.set(udid, forKey: "phone.lastUDID")
        launchWifiwatch()
    }

    // MARK: - Apple Watch (via comptest)

    private func queryWatch(udid: String) {
        let out = run("comptest", [udid])
        if let watch = parseWatch(out) {
            applyWatch(watch)
            return
        }
        // Cable unplugged: read the Watch over Wi-Fi lockdown instead.
        let wifi = run("wifiwatch", [udid, "--once"], timeout: 60)
        applyWatchJSON(wifi)
    }

    private func applyWatch(_ watch: WatchBattery) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.applyWatch(watch) }
            return
        }
        if let watch = watchChargingState.receive(watch, powerEvent: false, reportedCharging: nil, at: Date()) {
            publishWatch(watch)
        }
    }

    private func publishWatch(_ watch: WatchBattery) {
        lastWatchSuccess = watch.updatedAt
        defaults.set(watch.level,      forKey: "watch.lastLevel")
        defaults.set(watch.isCharging, forKey: "watch.lastCharging")
        defaults.set(watch.name,       forKey: "watch.lastName")
        defaults.set(watch.updatedAt, forKey: "watch.lastSyncTime")
        onWatchUpdate?(watch)
    }

    private func applyWatchJSON(_ output: String) {
        for line in output.components(separatedBy: "\n") {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["type"] as? String == "watch",
                  let level = json["level"] as? Int,
                  (0...100).contains(level) else { continue }
            // Keep source/charging metadata from one-shot power events too;
            // converting to a registry WatchBattery would discard its authority.
            handleJSON(line)
        }
    }

    private func parseWatch(_ output: String) -> WatchBattery? {
        var name     = ""
        var level    = -1
        var charging = false
        var inWatch  = false
        for line in output.components(separatedBy: "\n") {
            if line.contains("Checking watch") { inWatch = true }
            guard inWatch else { continue }
            if line.contains("DeviceName")             { name     = line.value(for: "DeviceName") }
            if line.contains("BatteryCurrentCapacity") { level    = Int(line.value(for: "BatteryCurrentCapacity")) ?? -1 }
            if line.contains("BatteryIsCharging")      { charging = line.value(for: "BatteryIsCharging").lowercased() == "true" }
        }
        guard level >= 0 else { return nil }
        return WatchBattery(name: name.isEmpty ? "Apple Watch" : name, level: level, isCharging: charging)
    }

    // MARK: - Stale timeouts

    private func restartBartbeat() {
        let cooldown: TimeInterval = 180
        if let last = lastBartbeatRestart, Date().timeIntervalSince(last) < cooldown { return }
        lastBartbeatRestart = Date()
        lastBartbeatOutput  = Date()  // reset so we don't loop immediately
        // Prefer SIGKILL: a wedged bartbeat can ignore SIGTERM and stay alive for hours.
        if let proc = bartbeat, proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
        bartbeat = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            self?.launchBartbeat()
        }
    }

    private func checkStale() {
        let now = Date()
        if let watch = watchChargingState.expire(at: now) {
            // Invalidate only the charging observation, preserving the actual
            // battery measurement date and never inventing "not charging".
            publishWatch(watch)
        }
        let recoveryTimeout: TimeInterval = 1800
        let retentionTimeout = DeviceRetention.timeout

        // Restart bartbeat if stdout has been silent for 3 min — even when success
        // timestamps were already cleared. Otherwise a wedged daemon is never replaced.
        let silent = lastBartbeatOutput.map { now.timeIntervalSince($0) > 180 }
            ?? (bartbeat?.isRunning == true && now.timeIntervalSince(lastBartbeatRestart ?? .distantPast) > 180)
        if silent {
            restartBartbeat()
        }

        // Keep trying to recover when a known phone/pad hasn't synced recently,
        // even if bartbeat is still emitting non-battery noise (connected/etc).
        let ud = defaults
        let phoneSyncAge = lastPhoneSuccess.map { now.timeIntervalSince($0) }
        let padSyncAge = (ud.object(forKey: "pad.lastSyncTime") as? Date)
            .map { now.timeIntervalSince($0) }
        if !silent, (phoneSyncAge ?? 0) > recoveryTimeout || (padSyncAge ?? 0) > recoveryTimeout {
            restartBartbeat()
        }

        let padStale   = lastPadSuccess.map   { now.timeIntervalSince($0) > retentionTimeout } ?? false

        // Watch: hide after the retention window without a successful query.
        if let t = lastWatchSuccess, now.timeIntervalSince(t) > retentionTimeout {
            lastWatchSuccess = nil
            DispatchQueue.main.async { [weak self] in self?.onWatchUpdate?(nil) }
        }

        // iPhone / iPad: hide after the retention window.
        let previousPhoneCount = phones.count + (legacyPhone == nil ? 0 : 1)
        phones.removeAll { now.timeIntervalSince($0.updatedAt) > retentionTimeout }
        if let cached = legacyPhone, now.timeIntervalSince(cached.updatedAt) > retentionTimeout {
            legacyPhone = nil
        }
        let activePhones = phones + (legacyPhone.map { [$0] } ?? [])
        if activePhones.count != previousPhoneCount {
            onPhoneUpdate?(activePhones, nil)
        }
        if padStale {
            lastPadSuccess = nil
            DispatchQueue.main.async { [weak self] in self?.onPadUpdate?(nil, nil, nil) }
        }
    }

    // MARK: - Process helpers

    @discardableResult
    private func run(_ binary: String, _ args: [String], timeout: TimeInterval = 10) -> String {
        runProcess((binDir as NSString).appendingPathComponent(binary), args, timeout: timeout)
    }

    private func runProcess(_ path: String, _ args: [String], timeout: TimeInterval) -> String {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: path)
        proc.arguments = args
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError  = err
        do {
            try proc.run()
        } catch {
            return ""
        }

        // Drain both pipes while the helper runs. Reading stdout only after exit
        // deadlocks as soon as either pipe fills its kernel buffer.
        let lock = NSLock()
        var outData = Data()
        let drain = DispatchGroup()
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = out.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); outData = data; lock.unlock()
            drain.leave()
        }
        drain.enter()
        DispatchQueue.global(qos: .utility).async {
            _ = err.fileHandleForReading.readDataToEndOfFile()
            drain.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        if proc.isRunning {
            Self.stopTimedOutHelper(proc)
        }
        drain.wait()
        lock.lock()
        let data = outData
        lock.unlock()
        return String(data: data, encoding: .utf8) ?? ""
    }

    static func stopTimedOutHelper(_ process: Process, grace: TimeInterval = 0.5) {
        guard process.isRunning else { return }
        process.terminate()
        let deadline = Date().addingTimeInterval(grace)
        while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

// MARK: - String helpers

private extension String {
    func value(for key: String) -> String {
        for line in components(separatedBy: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix(key + ":") {
                return t.dropFirst(key.count + 1).trimmingCharacters(in: .whitespaces)
            }
        }
        return ""
    }
}
