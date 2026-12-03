import Foundation

/// How long a device's last successful reading stays available after the device
/// stops reporting. During this window the UI shows the value as out of date;
/// afterwards iPhone, iPad, and Watch entries are dropped from automatic lists.
enum DeviceRetention {
    static let timeout: TimeInterval = 60 * 60
}
