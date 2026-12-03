import XCTest
@testable import Barttery

final class DeviceSettingsTests: XCTestCase {
    func testMigratesPrimaryPhonePreferencesWithoutSharingThemWithAnotherPhone() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = BatteryNotificationRule(direction: .below, percent: 37, enabled: true)
        defaults.set(try JSONEncoder().encode(["phone": [original]]), forKey: "batteryNotificationRules")
        defaults.set(24, forKey: "nm.phone.level")
        let settings = AppSettings(storage: defaults)

        settings.setVisible(false, id: "phone")
        settings.migrateDeviceSettings(from: "phone", to: "phone.abc")
        let restored = AppSettings(storage: defaults)
        XCTAssertFalse(restored.isVisible("phone.abc"))
        XCTAssertTrue(restored.isVisible("phone.def"))
        XCTAssertEqual(restored.rules(for: .phone, id: "phone.abc").first, original)
        XCTAssertEqual(restored.rules(for: .phone, id: "phone.abc").count, 4)
        XCTAssertEqual(defaults.integer(forKey: "nm.phone.abc.level"), 24)
        XCTAssertNil(defaults.object(forKey: "nm.phone.level"))
    }

    func testLegacyCategoryThresholdsAndFullRuleConfigurationSurviveReload() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let above = BatteryNotificationRule(direction: .above, percent: 88, enabled: true)
        let below = BatteryNotificationRule(direction: .below, percent: 17, enabled: true)
        defaults.set(try JSONEncoder().encode(["airPods": [80, 100]]), forKey: "notificationThresholds")
        defaults.set(try JSONEncoder().encode(["accessory.test": [above, below]]), forKey: "batteryNotificationRules")

        let settings = AppSettings(storage: defaults)
        XCTAssertNil(defaults.data(forKey: "notificationThresholds"))
        let headphoneRules = settings.rules(for: .headphones, id: "accessory.test")
        XCTAssertEqual(headphoneRules.count, 4)
        XCTAssertEqual(Array(headphoneRules.prefix(2)), [above, below])
        XCTAssertEqual(headphoneRules.filter(\.enabled).map(\.percent), [88, 17])

        var disabled = below
        disabled.enabled = false
        settings.setRule(disabled, at: 0, device: .headphones, id: "accessory.test")
        let restored = AppSettings(storage: defaults)
        let restoredRules = restored.rules(for: .headphones, id: "accessory.test")
        XCTAssertEqual(restoredRules[0], disabled)
        XCTAssertEqual(restoredRules[1], below)
        XCTAssertEqual(restored.rules(for: .airPods, id: "airPods").filter(\.enabled).map(\.percent), [80, 100])
    }

    func testAirPodsCaseDefaultsToLowAndFullChargeAndAllowsAllFourRules() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(storage: defaults)
        let rules = settings.rules(for: .airPodsCase, id: "airPodsCase")
        XCTAssertEqual(rules.count, 4)
        XCTAssertEqual(rules.filter(\.enabled).map(\.percent), [20, 100])
        XCTAssertEqual(rules[0].direction, .below)
        XCTAssertEqual(rules[1].direction, .equal)

        let above = BatteryNotificationRule(direction: .above, percent: 80, enabled: true)
        settings.setRule(above, at: 2, device: .airPodsCase, id: "airPodsCase")
        let restored = AppSettings(storage: defaults)
        XCTAssertEqual(restored.rules(for: .airPodsCase, id: "airPodsCase")[2], above)
    }

    func testThirdPartyAccessoriesDefaultToLowBatteryOnly() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(storage: defaults)
        for device in [BatteryDevice.keyboard, .mouse, .trackpad, .headphones, .other] {
            let rules = settings.rules(for: device, id: "thirdparty.\(device.rawValue)")
            XCTAssertEqual(rules.count, 4, "\(device.rawValue)")
            XCTAssertEqual(rules.filter(\.enabled).count, 1, "\(device.rawValue)")
            XCTAssertEqual(rules.first(where: \.enabled)?.direction, .below, "\(device.rawValue)")
            XCTAssertEqual(rules.first(where: \.enabled)?.percent, 20, "\(device.rawValue)")
        }
    }

    func testCustomPercentagesSurviveReload() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = AppSettings(storage: defaults)
        let custom = BatteryNotificationRule(direction: .above, percent: 87, enabled: true)
        settings.setRule(custom, at: 1, device: .mouse, id: "accessory.test")

        let restored = AppSettings(storage: defaults)
        let rules = restored.rules(for: .mouse, id: "accessory.test")
        XCTAssertEqual(rules[1].percent, 87)
        XCTAssertEqual(rules[1].direction, .above)
        XCTAssertTrue(rules[1].enabled)
    }

    func testDuplicateThresholdsAreNormalizedAndCannotStayActive() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let duplicate = BatteryNotificationRule(direction: .above, percent: 80, enabled: true)
        defaults.set(try JSONEncoder().encode(["accessory.test": [duplicate, duplicate]]),
                     forKey: "batteryNotificationRules")

        let restored = AppSettings(storage: defaults)
        let active = restored.rules(for: .mouse, id: "accessory.test")
            .filter { $0.enabled && $0.direction == .above && $0.percent == 80 }
        XCTAssertEqual(active.count, 1)

        let moved = BatteryNotificationRule(direction: .above, percent: 100, enabled: true)
        restored.setRule(moved, at: 0, device: .mouse, id: "accessory.test")
        let afterMove = restored.rules(for: .mouse, id: "accessory.test")
        XCTAssertEqual(afterMove.filter { $0.enabled && $0.direction == .above && $0.percent == 100 }.count, 1)
    }

    func testAccessoryWithBluetoothAddressKeepsSettingsIdentityAfterRename() {
        let accessory = AccessoryBattery(name: "Mouse", level: 50, charging: false, bluetoothAddress: "AA-BB")
        XCTAssertEqual(accessory.settingsID, accessory.renamed("Other name").settingsID)
        XCTAssertNotEqual(accessory.settingsID, accessory.legacySettingsID)
    }

    private func makeDefaults() throws -> (String, UserDefaults) {
        let suite = "DeviceSettingsTests.\(UUID().uuidString)"
        return (suite, try XCTUnwrap(UserDefaults(suiteName: suite)))
    }
}
