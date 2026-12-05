import XCTest
@testable import Barttery

final class RecoveryTests: XCTestCase {
    private let installedPath = "/Applications/Barttery.app/Contents/PlugIns/"
        + "BartteryWidget.appex/Contents/MacOS/BartteryWidget"
    private let installedAt = Date(timeIntervalSince1970: 200)

    private func process(startedAt: TimeInterval, path: String? = nil) -> WidgetExtensionRecovery.Process {
        WidgetExtensionRecovery.Process(
            pid: 42,
            startedAt: Date(timeIntervalSince1970: startedAt),
            executablePath: path ?? installedPath
        )
    }

    func testWidgetRecoveryTerminatesOnlyStaleExtensionProcesses() {
        let exists: (String) -> Bool = { $0 != "/deleted/BartteryWidget" }

        XCTAssertTrue(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 100),
            installedAt: installedAt, installedPath: installedPath, exists: exists))
        XCTAssertFalse(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 201),
            installedAt: installedAt, installedPath: installedPath, exists: exists))
        XCTAssertFalse(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 200),
            installedAt: installedAt, installedPath: installedPath, exists: exists))
        XCTAssertTrue(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 100, path: "/deleted/BartteryWidget"),
            installedAt: installedAt, installedPath: installedPath, exists: exists))
        XCTAssertTrue(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 201, path: "/tmp/Barttery.app/BartteryWidget"),
            installedAt: installedAt, installedPath: installedPath, exists: exists))
    }

    func testWidgetRecoveryDoesNotGuessAgeWithoutInstallationDate() {
        XCTAssertFalse(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 1),
            installedAt: nil, installedPath: installedPath, exists: { _ in true }))
        XCTAssertTrue(WidgetExtensionRecovery.isStale(
            process: process(startedAt: 1, path: "/tmp/Barttery.app/BartteryWidget"),
            installedAt: nil, installedPath: installedPath, exists: { _ in true }))
    }

    func testWidgetRecoveryReloadsWhenInstalledCopyOrBuildChanges() {
        XCTAssertTrue(WidgetExtensionRecovery.shouldRecover(
            previousBuild: nil, previousFingerprint: nil,
            build: "16", fingerprint: "a"))
        XCTAssertFalse(WidgetExtensionRecovery.shouldRecover(
            previousBuild: "16", previousFingerprint: "a",
            build: "16", fingerprint: "a"))
        XCTAssertTrue(WidgetExtensionRecovery.shouldRecover(
            previousBuild: "15", previousFingerprint: "a",
            build: "16", fingerprint: "a"))
        XCTAssertTrue(WidgetExtensionRecovery.shouldRecover(
            previousBuild: "16", previousFingerprint: "a",
            build: "16", fingerprint: "b"))
    }

    func testSigningIdentityChangeDetection() {
        XCTAssertFalse(InputMonitoringPermission.identityChanged(previous: nil, current: "a"))
        XCTAssertFalse(InputMonitoringPermission.identityChanged(previous: "a", current: "a"))
        XCTAssertTrue(InputMonitoringPermission.identityChanged(previous: "a", current: "b"))
    }

    func testRepairOfferRequiresDeniedAccessAndAChangedOrLostGrant() {
        func offer(_ status: InputMonitoringPermission.Status, identityChanged: Bool = false,
                   previouslyGranted: Bool = false, promptedThisBuild: Bool = false,
                   skipped: Bool = false) -> Bool {
            InputMonitoringPermission.shouldOfferRepair(
                status: status, identityChanged: identityChanged,
                previouslyGranted: previouslyGranted, promptedThisBuild: promptedThisBuild,
                skipped: skipped)
        }

        XCTAssertTrue(offer(.denied, identityChanged: true))
        XCTAssertTrue(offer(.denied, previouslyGranted: true))
        XCTAssertFalse(offer(.denied))
        XCTAssertFalse(offer(.unknown, previouslyGranted: true))
        XCTAssertFalse(offer(.granted, identityChanged: true))
        XCTAssertTrue(offer(.denied, identityChanged: true, promptedThisBuild: true))
        XCTAssertFalse(offer(.denied, previouslyGranted: true, promptedThisBuild: true))
        XCTAssertFalse(offer(.denied, previouslyGranted: true, skipped: true))
        XCTAssertFalse(offer(.denied, identityChanged: true, skipped: true))
    }
}
