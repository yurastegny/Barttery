import Foundation

/// How long a device's last successful reading stays available after the device
/// stops reporting. After this window the row is hidden from the menu and from
/// automatic widget lists.
enum DeviceRetention {
    static let timeout: TimeInterval = 30 * 60
}
