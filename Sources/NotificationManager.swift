import UserNotifications
import AppKit

enum BatteryDevice: String, CaseIterable {
    case mac, phone, pad, watch, airPods, airPodsCase, keyboard, mouse, trackpad, headphones, other

    var label: String {
        switch self {
        case .mac:        return "MacBook"
        case .phone:      return "iPhone"
        case .pad:        return "iPad"
        case .watch:      return "Apple Watch"
        case .airPods:    return "AirPods"
        case .airPodsCase: return "AirPods Case"
        case .keyboard:   return "Keyboard"
        case .mouse:      return "Mouse"
        case .trackpad:   return "Trackpad"
        case .headphones: return "Headphones"
        case .other:      return "Accessory"
        }
    }
}

class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    private struct DeviceState {
        var lastLevel: Int?
        var notifiedThresholds: Set<Int> = []
        var wasCharging = false
    }

    private var states: [String: DeviceState] = [:]

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let urlString = response.notification.request.content.userInfo["url"] as? String,
           let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
        completionHandler()
    }

    func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func check(device: BatteryDevice, level: Int, isCharging: Bool, id: String? = nil, name: String? = nil) {
        let settings = AppSettings.shared
        let key = id ?? device.rawValue
        let defaults = UserDefaults.standard
        var state = states[key] ?? DeviceState(
            lastLevel: defaults.object(forKey: "nm.\(key).level") as? Int,
            notifiedThresholds: Set(defaults.array(forKey: "nm.\(key).notified") as? [Int] ?? [])
        )
        defer {
            states[key] = state
            persist(key: key, state: state)
        }

        // Charging started or level rose → reset discharge notifications
        if isCharging && !state.wasCharging {
            state.notifiedThresholds = state.notifiedThresholds.filter { $0 >= 80 }
        }
        if let prev = state.lastLevel, level > prev {
            state.notifiedThresholds = state.notifiedThresholds.filter { $0 >= 80 }
        }
        state.wasCharging = isCharging

        let prev = state.lastLevel
        state.lastLevel = level

        // Charging thresholds: 80% and 100%
        for threshold in [80, 100] {
            // Fire when crossing from below to at/above — even if prev is nil (first observation while charging).
            let crossed = isCharging && level >= threshold && (prev == nil || prev! < threshold)
            if crossed,
               !state.notifiedThresholds.contains(threshold),
               settings.isThresholdEnabled(device: device, threshold: threshold) {
                send(key: key, name: name ?? device.label, level: threshold, isCharging: true)
                state.notifiedThresholds.insert(threshold)
            }
            if level < threshold { state.notifiedThresholds.remove(threshold) }
        }

        // Discharge threshold: 20%
        // Fire when level drops to/below 20% — prev check uses 0 as sentinel for first observation.
        let effectivePrev = prev ?? (level <= 20 ? 21 : level)
        guard !isCharging, effectivePrev > 20, level <= 20 else { return }
        if !state.notifiedThresholds.contains(20),
           settings.isThresholdEnabled(device: device, threshold: 20) {
            send(key: key, name: name ?? device.label, level: 20, isCharging: false)
            state.notifiedThresholds.insert(20)
        }
    }

    private func persist(key: String, state: DeviceState) {
        let ud = UserDefaults.standard
        if let level = state.lastLevel {
            ud.set(level, forKey: "nm.\(key).level")
        } else {
            ud.removeObject(forKey: "nm.\(key).level")
        }
        ud.set(Array(state.notifiedThresholds), forKey: "nm.\(key).notified")
    }

    private func send(key: String, name: String, level: Int, isCharging: Bool) {
        let content = UNMutableNotificationContent()
        content.title = name
        content.body  = isCharging
            ? (level == 100 ? "Fully charged" : "Charged to \(level)%")
            : "Time to charge — \(level)% remaining"
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "battery-\(key)-\(level)",
            content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }
}
