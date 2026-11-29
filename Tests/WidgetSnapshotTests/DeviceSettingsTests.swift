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

    func testLegacyCategoryThresholdsAndLowOnlyRulesSurviveReload() throws {
        let (suite, defaults) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let above = BatteryNotificationRule(direction: .above, percent: 88, enabled: true)
        let below = BatteryNotificationRule(direction: .below, percent: 17, enabled: true)
        defaults.set(try JSONEncoder().encode(["airPods": [80, 100]]), forKey: "notificationThresholds")
        defaults.set(try JSONEncoder().encode(["accessory.test": [above, below]]), forKey: "batteryNotificationRules")

        let settings = AppSettings(storage: defaults)
        XCTAssertNil(defaults.data(forKey: "notificationThresholds"))
        XCTAssertEqual(settings.rules(for: .headphones, id: "accessory.test"), [below])
        var disabled = below
        disabled.enabled = false
        settings.setRule(disabled, at: 0, device: .headphones, id: "accessory.test")
        let restored = AppSettings(storage: defaults)
        XCTAssertEqual(restored.rules(for: .headphones, id: "accessory.test"), [disabled])
        XCTAssertEqual(Array(restored.rules(for: .mouse, id: "accessory.test").prefix(2)), [above, disabled])
        XCTAssertEqual(restored.rules(for: .airPods, id: "airPods").filter(\.enabled).map(\.percent), [80, 100])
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
