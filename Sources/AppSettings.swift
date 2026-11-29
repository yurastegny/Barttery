import Foundation
import ServiceManagement
import Combine

enum BatteryThresholdDirection: String, Codable, Hashable {
    case below, above, equal

    var symbol: String {
        switch self {
        case .below: return "↓"
        case .above: return "↑"
        case .equal: return "="
        }
    }

    func crossed(_ threshold: Int, from previous: Int?, to level: Int) -> Bool {
        switch self {
        case .below: return level <= threshold && (previous.map { $0 > threshold } ?? true)
        case .above: return level >= threshold && (previous.map { $0 < threshold } ?? true)
        case .equal: return level == threshold && previous != threshold
        }
    }
}

struct BatteryNotificationRule: Codable, Hashable {
    var direction: BatteryThresholdDirection
    var percent: Int
    var enabled: Bool
    var muted: Bool? = nil

    var sendsNotifications: Bool { enabled && muted != true }
}

class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @Published var launchAtLogin: Bool
    @Published private(set) var hiddenDeviceIDs: Set<String> = []
    @Published private var notificationRules: [String: [BatteryNotificationRule]] = [:]
    private var legacyThresholds: [String: Set<Int>] = [:]

    private var bag = Set<AnyCancellable>()
    private var isRevertingLaunchAtLogin = false

    private let storage: UserDefaults

    init(storage: UserDefaults = .standard) {
        self.storage = storage
        launchAtLogin = SMAppService.mainApp.status == .enabled

        if let data = storage.data(forKey: "batteryCategoryThresholds") ?? storage.data(forKey: "notificationThresholds"),
           let decoded = try? JSONDecoder().decode([String: [Int]].self, from: data) {
            legacyThresholds = decoded.mapValues { Set($0) }
            storage.set(data, forKey: "batteryCategoryThresholds")
            storage.removeObject(forKey: "notificationThresholds")
        }

        $launchAtLogin.dropFirst().sink { [weak self] enabled in
            guard let self, !isRevertingLaunchAtLogin else { return }
            do {
                if enabled { try SMAppService.mainApp.register() }
                else       { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("Failed to update Launch at Login: \(error.localizedDescription)")
                DispatchQueue.main.async {
                    self.isRevertingLaunchAtLogin = true
                    self.launchAtLogin = SMAppService.mainApp.status == .enabled
                    self.isRevertingLaunchAtLogin = false
                }
            }
        }.store(in: &bag)

        hiddenDeviceIDs = Set(storage.stringArray(forKey: "hiddenDeviceIDs") ?? [])
        if let data = storage.data(forKey: "batteryNotificationRules"),
           let rules = try? JSONDecoder().decode([String: [BatteryNotificationRule]].self, from: data) {
            notificationRules = rules.mapValues { entries in
                entries.map { rule in
                    var validated = rule
                    validated.percent = min(100, max(1, rule.percent))
                    return validated
                }
            }
        }
    }

    func migrateDeviceSettings(from oldID: String, to id: String) {
        guard oldID != id else { return }
        if hiddenDeviceIDs.contains(oldID) {
            var hidden = hiddenDeviceIDs
            hidden.remove(oldID)
            hidden.insert(id)
            hiddenDeviceIDs = hidden
            storage.set(hidden.sorted(), forKey: "hiddenDeviceIDs")
        }
        if let previous = notificationRules.removeValue(forKey: oldID) {
            if notificationRules[id] == nil { notificationRules[id] = previous }
            persistRules()
        }
        let oldLevel = "nm.\(oldID).level"
        let newLevel = "nm.\(id).level"
        if let level = storage.object(forKey: oldLevel) {
            if storage.object(forKey: newLevel) == nil { storage.set(level, forKey: newLevel) }
            storage.removeObject(forKey: oldLevel)
        }
    }

    func isVisible(_ id: String) -> Bool {
        !hiddenDeviceIDs.contains(id)
    }

    func setVisible(_ visible: Bool, id: String) {
        if visible { hiddenDeviceIDs.remove(id) }
        else { hiddenDeviceIDs.insert(id) }
        storage.set(hiddenDeviceIDs.sorted(), forKey: "hiddenDeviceIDs")
    }

    func rules(for device: BatteryDevice, id: String) -> [BatteryNotificationRule] {
        let enabled = legacyThresholds[device.rawValue] ?? []
        let defaults: [BatteryNotificationRule] = [
            .init(direction: .below, percent: 20, enabled: enabled.contains(20)),
            .init(direction: .above, percent: 80, enabled: enabled.contains(80)),
            .init(direction: .above, percent: 100, enabled: enabled.contains(100)),
            .init(direction: .below, percent: 50, enabled: false)
        ]
        let saved = notificationRules[id] ?? []
        if device.lowBatteryOnly {
            return [saved.first { $0.direction == .below } ?? defaults[0]]
        }
        return Array(saved.prefix(defaults.count)) + defaults.dropFirst(saved.count)
    }

    func setRule(_ rule: BatteryNotificationRule, at index: Int, device: BatteryDevice, id: String) {
        var rules = rules(for: device, id: id)
        guard (1...100).contains(rule.percent), rules.indices.contains(index), rules[index] != rule,
              !device.lowBatteryOnly || rule.direction == .below else { return }
        let newlyEnabled = rule.sendsNotifications && !rules[index].sendsNotifications && !rules.contains(rule)
        if device.lowBatteryOnly, var saved = notificationRules[id],
           let savedIndex = saved.firstIndex(where: { $0.direction == .below }) {
            saved[savedIndex] = rule
            notificationRules[id] = saved
        } else if device.lowBatteryOnly, let saved = notificationRules[id] {
            notificationRules[id] = [rule] + saved
        } else {
            rules[index] = rule
            notificationRules[id] = rules
        }
        persistRules()
        if newlyEnabled {
            NotificationManager.shared.notifyOnEnable(rule, device: device, id: id, settings: self)
        }
    }

    private func persistRules() {
        if let data = try? JSONEncoder().encode(notificationRules) {
            storage.set(data, forKey: "batteryNotificationRules")
        }
    }
}
