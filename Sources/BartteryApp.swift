import SwiftUI
import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var widgetPublisher: WidgetSnapshotPublisher?

    func connectWidgets(to monitor: DeviceBatteryMonitor) {
        guard widgetPublisher == nil else { return }
        widgetPublisher = WidgetSnapshotPublisher(monitor: monitor)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // macOS can keep an old widget extension mapped after the app bundle is
        // replaced; chronod then rejects timelines until that process exits.
        WidgetExtensionRecovery.recoverIfNeeded()
        AppUpdater.shared.start()
    }
}

@main
enum BartteryEntryPoint {
    static func main() {
        if CommandLine.arguments == [CommandLine.arguments[0], "--read-classic-bluetooth-battery"] {
            BTHeadphonesReader.writeBatterySnapshot()
        } else {
            BartteryApp.main()
        }
    }
}

struct BartteryApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var monitor = DeviceBatteryMonitor()

    init() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            NotificationManager.shared.requestPermission()
        }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environmentObject(monitor)
                .onAppear { monitor.onPopupOpen() }
                .onDisappear { monitor.onPopupClose() }
        } label: {
            MenuBarLabel(monitor: monitor)
                .onAppear { appDelegate.connectWidgets(to: monitor) }
        }
        .menuBarExtraStyle(.window)
    }
}
