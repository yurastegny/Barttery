import XCTest
@testable import Barttery

final class MultiplePhoneTests: XCTestCase {
    @MainActor
    func testReadingsAreIndependentAndCachedByDeviceIdentifier() throws {
        let suite = "MultiplePhoneTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("ABC", forKey: "phone.lastUDID")
        defaults.set("Shared name", forKey: "phone.lastName")
        defaults.set(70, forKey: "phone.lastBattery")
        defaults.set(Date(), forKey: "phone.lastSyncTime")

        let reader = IDeviceReader(defaults: defaults)
        let legacy = try XCTUnwrap(reader.phones.first)
        XCTAssertEqual(reader.widgetID(for: legacy), "phone")
        XCTAssertEqual(legacy.level, 70)

        reader.handleJSON(#"{"type":"phone","udid":"DEF","name":"Shared name","level":20,"charging":true}"#)
        reader.handleJSON(#"{"type":"phone","udid":"abc","level":65,"charging":false}"#)

        let restored = IDeviceReader(defaults: defaults)
        XCTAssertEqual(restored.phones.map(\.level), [65, 20])
        XCTAssertEqual(restored.phones.map(\.name), ["Shared name", "Shared name"])
        XCTAssertEqual(restored.phones.map(\.charging), [false, true])
        XCTAssertEqual(restored.phones.map { restored.widgetID(for: $0) }, ["phone", "phone.def"])
        XCTAssertEqual(defaults.string(forKey: "phone.lastUDID"), "ABC")
    }
}
