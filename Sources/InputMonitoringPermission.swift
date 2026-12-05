import AppKit
import CryptoKit
import Foundation
import IOKit.hid
import OSLog
import Security

/// Input Monitoring (TCC `ListenEvent`) is keyed to the app's code-signing
/// identity. Replacing an installed app with a build signed by another
/// certificate (for example, an Apple Development build over a Developer ID
/// release) changes the designated requirement. macOS keeps the old toggle in
/// System Settings, but it no longer applies to the running app.
///
/// This helper detects that identity change and offers to clear the stale TCC
/// entry, which is the same fix as manually removing and re-adding the app.
enum InputMonitoringPermission {
    enum Status: Equatable {
        case granted
        case denied
        case unknown
    }

    static let skippedKey = "logitech.inputMonitoring.skipped"
    static let identityKey = "logitech.inputMonitoring.identity"
    static let wasGrantedKey = "logitech.inputMonitoring.wasGranted"
    static let promptedBuildKey = "logitech.inputMonitoring.promptedBuild"

    private static let logger = Logger(subsystem: "me.yura.barttery", category: "LogitechBattery")
    private static var isPresentingAlert = false

    static var status: Status {
        switch IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) {
        case kIOHIDAccessTypeGranted: return .granted
        case kIOHIDAccessTypeDenied: return .denied
        default: return .unknown
        }
    }

    static var isGranted: Bool { status == .granted }

    static var isSkipped: Bool {
        UserDefaults.standard.bool(forKey: skippedKey)
    }

    private static var buildNumber: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
    }

    private static var previouslyGranted: Bool {
        UserDefaults.standard.bool(forKey: wasGrantedKey)
    }

    private static var promptedThisBuild: Bool {
        UserDefaults.standard.string(forKey: promptedBuildKey) == buildNumber
    }

    static func rememberGrant() {
        UserDefaults.standard.set(true, forKey: wasGrantedKey)
    }

    static func shouldOfferRepair(status: Status, identityChanged: Bool,
                                   previouslyGranted: Bool, promptedThisBuild: Bool,
                                   skipped: Bool) -> Bool {
        guard !skipped, status == .denied else { return false }
        // A changed signing identity always invalidates the previous grant;
        // that is a one-time event because the new identity is stored at launch.
        if identityChanged { return true }
        return !promptedThisBuild && previouslyGranted
    }

    static func shouldOfferRepairNow(identityChanged: Bool) -> Bool {
        shouldOfferRepair(status: status,
                          identityChanged: identityChanged,
                          previouslyGranted: previouslyGranted,
                          promptedThisBuild: promptedThisBuild,
                          skipped: isSkipped)
    }

    static func skip() {
        UserDefaults.standard.set(true, forKey: skippedKey)
        UserDefaults.standard.set(buildNumber, forKey: promptedBuildKey)
    }

    static func requestAccess() {
        IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
    }

    /// Stores the designated requirement of this build. Returns true when the
    /// previous launch used a different signing identity, meaning the TCC grant
    /// macOS shows for this bundle no longer covers the running app.
    @discardableResult
    static func recordSigningIdentity() -> Bool {
        guard let current = designatedRequirementFingerprint() else { return false }
        let previous = UserDefaults.standard.string(forKey: identityKey)
        UserDefaults.standard.set(current, forKey: identityKey)
        let changed = identityChanged(previous: previous, current: current)
        if changed {
            logger.notice("Input Monitoring signing identity changed; the previous TCC grant may be stale")
        }
        return changed
    }

    static func identityChanged(previous: String?, current: String) -> Bool {
        guard let previous else { return false }
        return previous != current
    }

    static func openSystemSettings() {
        let modern = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ListenEvent"
        let legacy = "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
        if let url = URL(string: modern), NSWorkspace.shared.open(url) { return }
        if let url = URL(string: legacy) { NSWorkspace.shared.open(url) }
    }

    /// Shown after an update/install changed the signing identity, or from the
    /// menu when Input Monitoring is not currently granted.
    static func presentRepairAlert(automatic: Bool) {
        DispatchQueue.main.async {
            guard !isPresentingAlert else { return }
            if automatic {
                guard !isSkipped, status != .granted else { return }
            }
            isPresentingAlert = true
            defer { isPresentingAlert = false }
            UserDefaults.standard.set(buildNumber, forKey: promptedBuildKey)

            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.messageText = "Input Monitoring Needs Attention"
            alert.informativeText = """
            macOS may still show Barttery as enabled in Input Monitoring, but the permission no longer \
            applies to this copy. This happens after installing a build signed by a different certificate \
            (for example, a development build over a Developer ID release), or after some updates.

            Reset Permission clears only Barttery's stale Input Monitoring entry, then reopens the app so \
            macOS can ask for access again. Skip this if you don't use Logitech devices.
            """
            alert.addButton(withTitle: "Reset Permission…")
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Skip")
            alert.alertStyle = .warning

            switch alert.runModal() {
            case .alertFirstButtonReturn:
                resetAndRelaunch()
            case .alertSecondButtonReturn:
                openSystemSettings()
            case .alertThirdButtonReturn:
                skip()
            default:
                break
            }
        }
    }

    /// Clears the app's stale ListenEvent grant and relaunches. Re-requesting
    /// access in the same process immediately after `tccutil reset` is
    /// unreliable, so the fresh process asks again at normal launch.
    static func resetAndRelaunch() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let safeBundleID = bundleID.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
        let script = "do shell script \"/usr/bin/tccutil reset ListenEvent \(safeBundleID)\" with administrator privileges"
        guard let appleScript = NSAppleScript(source: script) else { return }

        var error: NSDictionary?
        appleScript.executeAndReturnError(&error)
        if let error {
            // -128 is the user cancelling the administrator prompt.
            let code = (error[NSAppleScript.errorNumber] as? NSNumber)?.intValue ?? 0
            if code != -128 {
                logger.error("Cannot reset Input Monitoring grant: \(String(describing: error), privacy: .public)")
                let failure = NSAlert()
                failure.messageText = "Could Not Reset Input Monitoring"
                failure.informativeText = """
                Open System Settings → Privacy & Security → Input Monitoring, remove Barttery, then add it \
                again from Applications.
                """
                failure.addButton(withTitle: "Open System Settings")
                failure.addButton(withTitle: "Cancel")
                if failure.runModal() == .alertFirstButtonReturn {
                    openSystemSettings()
                }
            }
            return
        }

        UserDefaults.standard.removeObject(forKey: skippedKey)
        logger.notice("Reset Input Monitoring grant; relaunching for a fresh permission prompt")
        relaunch()
    }

    private static func relaunch() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let path = Bundle.main.bundlePath
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "(while /bin/kill -0 \(pid) >/dev/null 2>&1; do /bin/sleep 0.1; done; /usr/bin/open \"\(path)\") &"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        try? task.run()
        NSApplication.shared.terminate(nil)
    }

    private static func designatedRequirementFingerprint() -> String? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var requirement: SecRequirement?
        var data: CFData?
        guard SecCodeCopyDesignatedRequirement(staticCode, [], &requirement) == errSecSuccess,
              let requirement,
              SecRequirementCopyData(requirement, [], &data) == errSecSuccess,
              let data else { return nil }
        let digest = SHA256.hash(data: data as Data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
