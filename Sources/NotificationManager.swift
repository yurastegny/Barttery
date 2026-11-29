import UserNotifications
import AppKit

enum BatteryDevice: String, CaseIterable {
    case mac, phone, pad, watch, airPods, airPodsCase, keyboard, mouse, trackpad, headphones, other

    var lowBatteryOnly: Bool {
        self == .airPodsCase || self == .headphones
    }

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

    private struct Reading {
        let level: Int
        let charging: Bool
        let name: String
    }

    private var readings: [String: Reading] = [:]

    private override init() {
        super.init()
        UNUserNotificationCenter.current().delegate = self
        let defaults = UserDefaults.standard
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("nm.") && key.hasSuffix(".notified") {
            defaults.removeObject(forKey: key)
        }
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

    func check(device: BatteryDevice, level: Int, charging: Bool, id: String? = nil, name: String? = nil) {
        let key = id ?? device.rawValue
        let defaults = UserDefaults.standard
        let levelKey = "nm.\(key).level"
        let previous = readings[key]?.level ?? defaults.object(forKey: levelKey) as? Int
        let reading = Reading(level: level, charging: charging, name: name ?? device.label)
        readings[key] = reading
        if previous != level { defaults.set(level, forKey: levelKey) }

        let settings = AppSettings.shared
        guard settings.isVisible(key) else { return }
        let rules = settings.rules(for: device, id: key)
        var sent = Set<BatteryNotificationRule>()
        for rule in rules where rule.sendsNotifications && matches(rule, reading: reading, previous: previous) {
            if sent.insert(rule).inserted {
                send(key: key, name: reading.name, rule: rule, level: level)
            }
        }
    }

    func notifyOnEnable(_ rule: BatteryNotificationRule, device: BatteryDevice, id: String, settings: AppSettings) {
        guard settings.isVisible(id), rule.sendsNotifications else { return }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self, weak settings] granted, _ in
            guard granted else { return }
            DispatchQueue.main.async {
                guard let self, let settings, settings.isVisible(id), settings.rules(for: device, id: id).contains(rule),
                      let reading = self.readings[id], self.matches(rule, reading: reading, previous: nil) else { return }
                self.send(key: id, name: reading.name, rule: rule, level: reading.level)
            }
        }
    }

    private func matches(_ rule: BatteryNotificationRule, reading: Reading, previous: Int?) -> Bool {
        if rule.direction == .below && reading.charging { return false }
        return rule.direction.crossed(rule.percent, from: previous, to: reading.level)
    }

    private func send(key: String, name: String, rule: BatteryNotificationRule, level: Int) {
        let content = UNMutableNotificationContent()
        content.title = name
        switch rule.direction {
        case .below: content.body = "Time to charge — \(level)% remaining"
        case .above, .equal: content.body = level == 100 ? "Fully charged" : "Battery reached \(level)%"
        }
        content.sound = .default
        let req = UNNotificationRequest(
            identifier: "battery-\(key)-\(rule.direction.rawValue)-\(rule.percent)",
            content: content, trigger: nil
        )
        UNUserNotificationCenter.current().add(req)
    }
}
