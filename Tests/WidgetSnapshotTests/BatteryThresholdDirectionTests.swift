import XCTest
@testable import Barttery

final class BatteryThresholdDirectionTests: XCTestCase {
    func testCustomLowThresholdFiresOnEntryAndCanFireAgainAfterRecovery() {
        let direction = BatteryThresholdDirection.below
        XCTAssertTrue(direction.crossed(17, from: 18, to: 17))
        XCTAssertFalse(direction.crossed(17, from: 17, to: 16))
        XCTAssertFalse(direction.crossed(17, from: 16, to: 18))
        XCTAssertTrue(direction.crossed(17, from: 18, to: 16))
    }

    func testCustomHighThresholdFiresOnEntryAndSupportsFullCharge() {
        let direction = BatteryThresholdDirection.above
        XCTAssertTrue(direction.crossed(88, from: 87, to: 89))
        XCTAssertFalse(direction.crossed(88, from: 89, to: 100))
        XCTAssertTrue(direction.crossed(100, from: 99, to: 100))
        XCTAssertFalse(direction.crossed(100, from: 100, to: 100))
    }

    func testEqualThresholdRequiresAnExactReadingAndFiresOncePerEntry() {
        let direction = BatteryThresholdDirection.equal
        XCTAssertFalse(direction.crossed(50, from: 49, to: 51))
        XCTAssertTrue(direction.crossed(50, from: 49, to: 50))
        XCTAssertFalse(direction.crossed(50, from: 50, to: 50))
        XCTAssertTrue(direction.crossed(50, from: 51, to: 50))
    }
}
