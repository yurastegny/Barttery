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
        var rulesChanged = false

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
        if let data = storage.data(forKey: "batteryNotificationRules") {
            do {
                let rules = try JSONDecoder().decode([String: [BatteryNotificationRule]].self, from: data)
                let normalized = rules.mapValues { Self.normalizedRules($0) }
                notificationRules = normalized
                rulesChanged = normalized != rules
            } catch {
                NSLog("Cannot decode battery notification rules: \(error.localizedDescription)")
            }
        }

        // The SwiftPM/DMG development build used com.yura.barttery before the
        // identifiers were unified. Import those settings once so custom
        // notification points survive switching or reinstalling builds.
        if storage === UserDefaults.standard,
           storage.data(forKey: "batteryNotificationRules") == nil,
           let legacy = UserDefaults(suiteName: "com.yura.barttery") {
            let legacyRules = legacy.data(forKey: "batteryNotificationRules")
            let legacyThresholdsData = legacy.data(forKey: "batteryCategoryThresholds")
                ?? legacy.data(forKey: "notificationThresholds")
            let legacyHidden = legacy.stringArray(forKey: "hiddenDeviceIDs")
            if legacyRules != nil || legacyThresholdsData != nil || legacyHidden != nil {
                if let legacyRules { storage.set(legacyRules, forKey: "batteryNotificationRules") }
                if let legacyThresholdsData { storage.set(legacyThresholdsData, forKey: "batteryCategoryThresholds") }
                if let legacyHidden { storage.set(legacyHidden, forKey: "hiddenDeviceIDs") }
                for key in legacy.dictionaryRepresentation().keys
                    where key.hasPrefix("nm.") && key.hasSuffix(".level") {
                    if let value = legacy.object(forKey: key) { storage.set(value, forKey: key) }
                }
                if let legacyRules,
                   let decoded = try? JSONDecoder().decode([String: [BatteryNotificationRule]].self, from: legacyRules) {
                    notificationRules = decoded.mapValues { Self.normalizedRules($0) }
                    rulesChanged = true
                }
                if let legacyThresholdsData,
                   let decoded = try? JSONDecoder().decode([String: [Int]].self, from: legacyThresholdsData) {
                    legacyThresholds = decoded.mapValues { Set($0) }
                }
                hiddenDeviceIDs = Set(legacyHidden ?? [])
            }
        }
        if rulesChanged { persistRules() }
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
        let defaults: [BatteryNotificationRule]
        if device == .airPodsCase {
            defaults = [
                .init(direction: .below, percent: 20, enabled: true),
                .init(direction: .equal, percent: 100, enabled: true),
                .init(direction: .above, percent: 80, enabled: false),
                .init(direction: .below, percent: 50, enabled: false)
            ]
        } else if device.isAccessory {
            defaults = [
                .init(direction: .below, percent: 20, enabled: true),
                .init(direction: .above, percent: 80, enabled: false),
                .init(direction: .above, percent: 100, enabled: false),
                .init(direction: .below, percent: 50, enabled: false)
            ]
        } else {
            defaults = [
                .init(direction: .below, percent: 20, enabled: enabled.contains(20)),
                .init(direction: .above, percent: 80, enabled: enabled.contains(80)),
                .init(direction: .above, percent: 100, enabled: enabled.contains(100)),
                .init(direction: .below, percent: 50, enabled: false)
            ]
        }
        let saved = notificationRules[id] ?? []
        return Array(saved.prefix(defaults.count)) + defaults.dropFirst(saved.count)
    }

    /// Keep one active rule per direction/percent. Older builds could persist
    /// duplicate points, which made one of the user's custom thresholds look lost.
    private static func normalizedRules(_ entries: [BatteryNotificationRule]) -> [BatteryNotificationRule] {
        var result = entries.map { rule in
            var validated = rule
            validated.percent = min(100, max(1, rule.percent))
            return validated
        }
        var firstIndex: [String: Int] = [:]
        for index in result.indices {
            let key = "\(result[index].direction.rawValue)-\(result[index].percent)"
            guard let previous = firstIndex[key] else {
                firstIndex[key] = index
                continue
            }
            if result[previous].enabled && !result[index].enabled {
                // keep the enabled one
            } else if !result[previous].enabled && result[index].enabled {
                result[previous].enabled = false
                result[previous].muted = nil
                firstIndex[key] = index
            } else {
                result[index].enabled = false
                result[index].muted = nil
            }
        }
        return result
    }

    func setRule(_ rule: BatteryNotificationRule, at index: Int, device: BatteryDevice, id: String) {
        var rules = rules(for: device, id: id)
        guard (1...100).contains(rule.percent), rules.indices.contains(index), rules[index] != rule else { return }
        let newlyEnabled = rule.sendsNotifications && !rules[index].sendsNotifications && !rules.contains(rule)
        rules[index] = rule
        if rule.enabled {
            // Moving a threshold onto an existing point must not leave two
            // active rules with the same direction and percentage.
            for other in rules.indices where other != index &&
                rules[other].direction == rule.direction && rules[other].percent == rule.percent {
                rules[other].enabled = false
                rules[other].muted = nil
            }
        }
        notificationRules[id] = rules
        persistRules()
        if newlyEnabled {
            NotificationManager.shared.requestPermission()
        }
    }

    private func persistRules() {
        if let data = try? JSONEncoder().encode(notificationRules) {
            storage.set(data, forKey: "batteryNotificationRules")
        }
    }
}
