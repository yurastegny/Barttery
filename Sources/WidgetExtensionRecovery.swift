import Darwin
import Foundation
import OSLog
import Security

/// macOS can keep a WidgetKit extension process alive across app updates. When
/// the app bundle on disk is replaced, `chronod` may keep the old extension
/// mapped and reject new timelines with "Bundle version did not match" until
/// that process exits. This used to require `killall chronod`.
///
/// Every launch scans for widget-extension processes owned by the current user
/// whose code-signing identity matches our embedded extension and terminates
/// the stale ones. A new build or a changed extension executable also requests
/// fresh timelines so WidgetKit refreshes its cached timeline data.
enum WidgetExtensionRecovery {
    static let buildKey = "widgetExtensionRecovery.lastBuild"
    static let fingerprintKey = "widgetExtensionRecovery.lastFingerprint"
    static let extensionName = "BartteryWidget"
    static let extensionBundleName = "BartteryWidget.appex"

    private static let logger = Logger(subsystem: "me.yura.barttery", category: "Widget")

    struct Process: Equatable {
        let pid: Int32
        let startedAt: Date
        let executablePath: String
    }

    private struct SigningIdentity: Equatable {
        let identifier: String
        let team: String?
    }

    /// A process is stale when its executable disappeared, it runs from a
    /// different copy of the app, or it started before the installed extension
    /// was written.
    static func isStale(process: Process, installedAt: Date?, installedPath: String,
                        exists: (String) -> Bool) -> Bool {
        guard exists(process.executablePath) else { return true }
        let processPath = URL(fileURLWithPath: process.executablePath).standardizedFileURL.path
        let installedURL = URL(fileURLWithPath: installedPath).standardizedFileURL.path
        if processPath != installedURL { return true }
        if let installedAt, process.startedAt < installedAt { return true }
        return false
    }

    /// Changes to the build number or to the installed extension trigger a
    /// timeline reload. Nil defaults mean "first launch for this app copy".
    static func shouldRecover(previousBuild: String?, previousFingerprint: String?,
                              build: String, fingerprint: String) -> Bool {
        previousBuild != build || previousFingerprint != fingerprint
    }

    static func recoverIfNeeded(bundle: Bundle = .main, defaults: UserDefaults = .standard,
                                reload: () -> Void = { WidgetSnapshotPublisher.reloadAllWidgets() }) {
        guard bundle.object(forInfoDictionaryKey: "BartteryWidgetsEnabled") as? Bool == true else { return }
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
              !version.isEmpty,
              let plugins = bundle.builtInPlugInsURL,
              let extensionBundle = Bundle(url: plugins.appendingPathComponent(extensionBundleName)),
              let executable = extensionBundle.executableURL else {
            logger.notice("Widget recovery skipped: embedded extension unavailable")
            return
        }

        let fingerprint = fingerprint(of: executable)
        let previousBuild = defaults.string(forKey: buildKey)
        let previousFingerprint = defaults.string(forKey: fingerprintKey)
        let installedCopyChanged = shouldRecover(previousBuild: previousBuild,
                                                 previousFingerprint: previousFingerprint,
                                                 build: version, fingerprint: fingerprint)

        // Remember the installed copy even if signing validation fails below.
        defaults.set(version, forKey: buildKey)
        defaults.set(fingerprint, forKey: fingerprintKey)

        guard let expectedIdentity = installedIdentity(at: extensionBundle.bundleURL,
                                                       expectedIdentifier: extensionBundle.bundleIdentifier) else {
            logger.notice("Widget recovery skipped: extension signature could not be verified")
            if installedCopyChanged { reload() }
            return
        }

        let installedAt = modificationDate(of: executable)
        let processes = currentUserPIDs().compactMap {
            process(pid: $0, name: extensionName)
        }
        var terminated = 0
        for candidate in processes {
            guard let identity = runningIdentity(pid: candidate.pid),
                  matches(identity, expectedIdentity),
                  isStale(process: candidate, installedAt: installedAt,
                          installedPath: executable.path,
                          exists: { FileManager.default.fileExists(atPath: $0) }) else { continue }
            if kill(candidate.pid, SIGTERM) == 0 {
                terminated += 1
            }
        }

        if terminated > 0 || installedCopyChanged {
            logger.notice("Post-update widget recovery: build=\(version, privacy: .public) terminated=\(terminated, privacy: .public)")
            reload()
        }
    }

    // MARK: - Installed extension identity

    private static func fingerprint(of executable: URL) -> String {
        var info = stat()
        guard stat(executable.path, &info) == 0 else { return "missing" }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        let changed = Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1_000_000_000
        return "\(executable.path)|\(info.st_ino)|\(info.st_size)|\(modified)|\(changed)"
    }

    private static func modificationDate(of executable: URL) -> Date? {
        var info = stat()
        guard stat(executable.path, &info) == 0 else { return nil }
        let modified = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        let changed = Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1_000_000_000
        return Date(timeIntervalSince1970: max(modified, changed))
    }

    private static func installedIdentity(at url: URL, expectedIdentifier: String?) -> SigningIdentity? {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode,
              SecStaticCodeCheckValidity(staticCode, [], nil) == errSecSuccess,
              let identifier = expectedIdentifier else { return nil }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode,
                                            SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              values[kSecCodeInfoIdentifier as String] as? String == identifier else { return nil }
        return SigningIdentity(identifier: identifier,
                               team: values[kSecCodeInfoTeamIdentifier as String] as? String)
    }

    private static func runningIdentity(pid: Int32) -> SigningIdentity? {
        var code: SecCode?
        let attributes = [
            kSecGuestAttributePid: pid as CFNumber,
            kSecGuestAttributeDynamicCode: true
        ] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &code) == errSecSuccess,
              let code else { return nil }

        var information: CFDictionary?
        // Security accepts dynamic code here; Swift imports only the static CF type.
        let staticCode = unsafeBitCast(code, to: SecStaticCode.self)
        guard SecCodeCopySigningInformation(staticCode,
                                            SecCSFlags(rawValue: kSecCSSigningInformation),
                                            &information) == errSecSuccess,
              let values = information as? [String: Any],
              let identifier = values[kSecCodeInfoIdentifier as String] as? String else { return nil }
        return SigningIdentity(identifier: identifier,
                               team: values[kSecCodeInfoTeamIdentifier as String] as? String)
    }

    /// Accept an installed extension signed by a different certificate for the
    /// same team (for example, an Apple Development build replacing a Developer
    /// ID release). Ad-hoc builds have no team, so the bundle identifier is the
    /// only stable part; the process name and extension path are checked too.
    private static func matches(_ running: SigningIdentity, _ installed: SigningIdentity) -> Bool {
        guard running.identifier == installed.identifier else { return false }
        if let runningTeam = running.team, let installedTeam = installed.team {
            return runningTeam == installedTeam
        }
        return true
    }

    // MARK: - Process enumeration

    private static func currentUserPIDs() -> [Int32] {
        var pids = [Int32](repeating: 0, count: 4096)
        let bytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_UID_ONLY), UInt32(getuid()), buffer.baseAddress,
                          Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        return Array(pids.prefix(Int(bytes) / MemoryLayout<Int32>.stride)).filter { $0 > 0 }
    }

    private static func process(pid: Int32, name: String) -> Process? {
        guard let info = bsdInfo(pid: pid), info.pbi_uid == getuid() else { return nil }
        let processName = withUnsafeBytes(of: info.pbi_name) {
            String(bytes: $0.prefix { $0 != 0 }, encoding: .utf8)
        }
        guard processName == name,
              let path = executablePath(pid: pid),
              URL(fileURLWithPath: path).lastPathComponent == name else { return nil }
        let start = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        return Process(pid: pid, startedAt: Date(timeIntervalSince1970: start), executablePath: path)
    }

    private static func bsdInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info,
                                Int32(MemoryLayout<proc_bsdinfo>.stride))
        guard size == Int32(MemoryLayout<proc_bsdinfo>.stride) else { return nil }
        return info
    }

    private static func executablePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(cString: buffer)
    }
}
