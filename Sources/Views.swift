import SwiftUI
import AppKit

private let popupExpandAnimation: Animation = .easeInOut(duration: 0.2)
private let popupCornerRadius: CGFloat = 14

private struct MenuHeaderButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundColor(configuration.isPressed ? .primary : .secondary)
    }
}

// MARK: - Menu bar icon

struct MenuBarLabel: View {
    @ObservedObject var monitor: DeviceBatteryMonitor

    var body: some View {
        Image(nsImage: monitor.menuBarIcon)
            .renderingMode(.template)
            .interpolation(.high)
            .antialiased(true)
            .frame(maxHeight: .infinity)
    }
}

// MARK: - Popup window

struct MenuContentView: View {
    @EnvironmentObject var monitor: DeviceBatteryMonitor
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var updater = AppUpdater.shared
    @State private var contentHeight: CGFloat = 0
    @State private var editing = false
    @State private var inputMonitoringGranted = InputMonitoringPermission.isGranted

    var body: some View {
        let fitted = contentHeight > 1 ? min(contentHeight, Self.maxPopupHeight) : nil
        let scrolling = fitted.map { contentHeight > $0 + 1 } ?? false

        ScrollView(.vertical, showsIndicators: scrolling) {
            menuStack
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MenuContentHeightKey.self,
                            value: geo.size.height
                        )
                    }
                )
        }
        .scrollContentBackground(.hidden)
        .frame(width: 360, alignment: .top)
        .frame(height: fitted, alignment: .top)
        .onPreferenceChange(MenuContentHeightKey.self) { newValue in
            guard abs(newValue - contentHeight) > 0.5 else { return }
            if contentHeight <= 1 {
                contentHeight = newValue
            } else {
                withAnimation(popupExpandAnimation) { contentHeight = newValue }
            }
        }
        .background(MenuBarWindowHeightAnimator(height: fitted ?? 0))
        .onAppear { inputMonitoringGranted = InputMonitoringPermission.isGranted }
        .onDisappear { editing = false }
    }

    private static var maxPopupHeight: CGFloat {
        guard let screen = NSScreen.main else { return 800 }
        return max(240, screen.visibleFrame.height - 12)
    }

    private var menuStack: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Barttery")
                    .font(.system(size: 14, weight: .regular))
                    .foregroundColor(.secondary)
                Spacer()
                Button {
                    withAnimation(popupExpandAnimation) { editing.toggle() }
                } label: {
                    Text(editing ? "Done" : "Edit")
                        .font(.system(size: 14, weight: .regular))
                }
                .buttonStyle(MenuHeaderButtonStyle())
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)

            VStack(spacing: 18) {
                if let mac = monitor.macBattery {
                    DeviceRow(icon: "macbook", name: monitor.macName,
                              battery: mac.level, state: mac.state, device: .mac, editing: editing)
                }
                if let pods = monitor.airPodsBattery {
                    AirPodsRow(name: monitor.airPodsName, battery: pods,
                               updatedAt: monitor.syncTimes[BatteryDevice.airPods.rawValue], editing: editing)
                }
                ForEach(monitor.accessories, id: \.displayID) { acc in
                    DeviceRow(icon: acc.icon, name: acc.name, battery: acc.level,
                              state: acc.charging ? .charging : .discharging, device: acc.batteryDevice,
                              editing: editing, deviceID: acc.settingsID, chargingKnown: acc.chargingKnown,
                              updatedAt: acc.updatedAt, showsUpdateAge: true)
                }
                ForEach(monitor.phones) { phone in
                    DeviceRow(icon: "iphone", name: phone.name, battery: phone.level,
                              state: phone.charging == true ? .charging : .discharging, device: .phone,
                              editing: editing, deviceID: phone.settingsID,
                              chargingKnown: phone.charging != nil, updatedAt: phone.updatedAt)
                }
                if let pct = monitor.padBattery {
                    DeviceRow(icon: "ipad", name: monitor.padName,
                              battery: pct, state: monitor.padCharging ? .charging : .discharging, device: .pad, editing: editing, updatedAt: monitor.syncTimes[BatteryDevice.pad.rawValue])
                }
                if let watch = monitor.watchBattery {
                    DeviceRow(icon: "applewatch", name: watch.name,
                              battery: watch.level, state: watch.isCharging ? .charging : .discharging,
                              device: .watch, editing: editing, chargingKnown: watch.chargingKnown, updatedAt: watch.updatedAt)
                }
            }
            .padding(.leading, 20)
            .padding(.trailing, 16)
            .padding(.top, 12)
            .padding(.bottom, 12)

            Button {
                settings.launchAtLogin.toggle()
            } label: {
                HStack {
                    Text("Launch at Login")
                    Spacer()
                    if settings.launchAtLogin {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .font(.system(size: 14, weight: .regular))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if !inputMonitoringGranted {
                Button {
                    InputMonitoringPermission.presentRepairAlert(automatic: false)
                } label: {
                    HStack {
                        Text("Logitech Input Monitoring…")
                        Spacer()
                        Image(systemName: "exclamationmark.triangle")
                            .foregroundColor(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .regular))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }

            if updater.isUpdateAvailable {
                Button {
                    updater.showUpdate()
                } label: {
                    HStack {
                        Text("Update Available…")
                        Spacer()
                        Image(systemName: "arrow.down.circle")
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .font(.system(size: 14, weight: .regular))
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .disabled(!updater.canCheckForUpdates)
            }

            Divider().padding(.horizontal, 16)

            HStack(alignment: .center) {
                if editing {
                    let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                    Button(version.map { "Barttery v\($0)" } ?? "Barttery") {
                        NSWorkspace.shared.open(URL(string: "https://github.com/yurastegny/barttery")!)
                    }
                    .buttonStyle(MenuHeaderButtonStyle())
                    .offset(y: -1)
                } else if let cycles = monitor.macBattery?.cycleCount, cycles > 0 {
                    Text("MacBook: \(cycles) cycles")
                        .foregroundColor(.secondary)
                        .offset(y: -1)
                }
                Spacer()
                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.system(size: 14, weight: .regular))
                .offset(y: -1)
            }
            .font(.system(size: 14, weight: .regular))
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

}

private struct MenuContentHeightKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MenuBarWindowHeightAnimator: View, Animatable {
    var height: CGFloat

    var animatableData: CGFloat {
        get { height }
        set { height = newValue }
    }

    var body: some View {
        MenuBarWindowHeightSync(contentHeight: height)
    }
}

private struct MenuBarWindowHeightSync: NSViewRepresentable {
    let contentHeight: CGFloat

    func makeNSView(context: Context) -> NSVisualEffectView {
        let effect = NSVisualEffectView()
        effect.material = .menu
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = popupCornerRadius
        effect.layer?.cornerCurve = .continuous
        effect.layer?.masksToBounds = true
        return effect
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        let apply = {
            Self.applyWindowShape(probe: nsView)
            Self.resize(window: nsView.window, contentHeight: contentHeight)
        }
        if nsView.window == nil {
            DispatchQueue.main.async(execute: apply)
        } else {
            apply()
        }
    }

    private static func applyWindowShape(probe: NSView) {
        guard let window = probe.window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
        setWindowCornerRadius(window, popupCornerRadius)
        applyMenuMaterial(from: window.contentView, probe: probe)
        window.invalidateShadow()
    }

    private static func isAncestor(_ view: NSView, of descendant: NSView) -> Bool {
        var current: NSView? = descendant
        while let node = current {
            if node === view { return true }
            current = node.superview
        }
        return false
    }

    private static func applyMenuMaterial(from start: NSView?, probe: NSView) {
        guard let start else { return }
        func walk(_ view: NSView) {
            if let effect = view as? NSVisualEffectView {
                effect.material = .menu
                effect.blendingMode = .behindWindow
                effect.state = .active
            }
            if #available(macOS 26.0, *),
               let glass = view as? NSGlassEffectView,
               glass.bounds.width > 200,
               !isAncestor(glass, of: probe) {
                glass.isHidden = true
            }
            view.subviews.forEach(walk)
        }
        var root: NSView? = start
        while let superview = root?.superview { root = superview }
        if let root { walk(root) }
    }

    private static func setWindowCornerRadius(_ window: NSWindow, _ radius: CGFloat) {
        guard let cls: AnyClass = object_getClass(window) else { return }
        for name in [
            "_setCornerRadius:",
            "_setEffectiveCornerRadius:",
            "_setTopCornerRadius:",
            "_setBottomCornerRadius:"
        ] {
            let sel = NSSelectorFromString(name)
            guard let method = class_getInstanceMethod(cls, sel) else { continue }
            let fn = unsafeBitCast(
                method_getImplementation(method),
                to: (@convention(c) (AnyObject, Selector, CGFloat) -> Void).self
            )
            fn(window, sel, radius)
        }
        for name in ["_updateCornerMask", "_cornerMaskChanged"] {
            let sel = NSSelectorFromString(name)
            if window.responds(to: sel) { window.perform(sel) }
        }
    }

    private static func resize(window: NSWindow?, contentHeight: CGFloat) {
        guard let window, let contentView = window.contentView, contentHeight > 1 else { return }
        let top = window.frame.maxY
        let screenMinY = (window.screen ?? NSScreen.main)?.visibleFrame.minY ?? 0
        let chrome = window.frame.height - contentView.frame.height
        let capped = min(
            contentHeight + chrome,
            max(120, top - screenMinY)
        )
        guard abs(capped - window.frame.height) > 0.05 else { return }
        var frame = window.frame
        frame.size.height = capped
        frame.origin.y = top - capped
        window.setFrame(frame, display: true, animate: false)
    }
}

// MARK: - Device row

struct DeviceRow: View {
    let icon: String
    let name: String
    let battery: Int
    let state: ChargeState
    let device: BatteryDevice
    let editing: Bool
    var deviceID: String? = nil
    var chargingKnown: Bool = true
    var updatedAt: Date? = nil
    var showsUpdateAge = false
    var levelText: String? = nil

    @ObservedObject private var settings = AppSettings.shared
    @State private var expanded = false

    private var id: String { deviceID ?? device.rawValue }

    var body: some View {
        let visible = settings.isVisible(id)
        if editing || visible {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: icon)
                        .font(.system(size: 17))
                        .frame(width: 26, height: 22)
                        .foregroundStyle(visible ? Color.primary : Color.secondary)

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(name)
                                .font(.system(size: 17))
                                .foregroundStyle(visible ? Color.primary : Color.secondary)
                            Spacer()
                            if editing {
                                Color.clear.frame(width: 34, height: 1)
                            } else {
                                HStack(spacing: 6) {
                                    if let chargeIcon {
                                        Image(systemName: chargeIcon)
                                            .font(.system(size: 12, weight: .medium))
                                            .help("Battery status")
                                    }
                                    Text(levelText ?? "\(battery)%").font(.system(size: 17))
                                }
                            }
                        }
                        .frame(height: 22)
                        if visible {
                            BatteryBar(level: battery).frame(height: 1)
                        } else {
                            Capsule().fill(Color.secondary.opacity(0.2)).frame(height: 1)
                        }
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    withAnimation(popupExpandAnimation) { expanded.toggle() }
                }

                .overlay(alignment: .topTrailing) {
                    if editing {
                        Toggle("Show \(name)", isOn: Binding(
                            get: { settings.isVisible(id) },
                            set: { settings.setVisible($0, id: id) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.mini)
                        .frame(height: 22)
                    }
                }

                if expanded {
                    NotificationThresholdRow(device: device, id: id, editing: editing,
                                             updatedAt: updatedAt, showsUpdateAge: showsUpdateAge)
                        .padding(.leading, 38)
                        .padding(.top, -2)
                        .transition(.opacity)
                }
            }
        }
    }

    private var chargeIcon: String? {
        if !chargingKnown { return nil }
        switch state {
        case .charging:     return "bolt.fill"
        case .plugged:      return "powerplug.fill"
        case .paused:       return "pause.fill"
        case .discharging:  return nil
        }
    }

}

// MARK: - Battery bar

struct BatteryBar: View {
    let level: Int

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.2))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(6, geo.size.width * CGFloat(level) / 100))
                }
            }
    }

    private var barColor: Color {
        let color = batteryColor(level)
        return level > 40 && colorScheme == .dark ? color.opacity(0.65) : color
    }
}

// MARK: - AirPods row

struct AirPodsRow: View {
    let name: String
    let battery: AirPodsBattery
    let updatedAt: Date?

    let editing: Bool

    var body: some View {
        if let barLevel = podsBarLevel {
            DeviceRow(icon: isPro ? "airpodspro" : "airpods", name: name, battery: barLevel,
                      state: battery.leftCharging || battery.rightCharging ? .charging : .discharging,
                      device: .airPods, editing: editing, updatedAt: updatedAt,
                      levelText: podsLevelText)
        }
        if let caseLevel = battery.case {
            DeviceRow(icon: isPro ? "airpodspro.chargingcase.wireless" : "airpods.chargingcase",
                      name: "\(name) Case", battery: caseLevel,
                      state: battery.caseCharging ? .charging : .discharging,
                      device: .airPodsCase, editing: editing, updatedAt: updatedAt)
        }
    }

    private var isPro: Bool { name.lowercased().contains("pro") }

    private var podsBarLevel: Int? {
        [battery.left, battery.right].compactMap { $0 }.min()
    }

    private var podsLevelText: String {
        switch (battery.left, battery.right) {
        case (let l?, let r?) where l != r: return "L\(l)%  R\(r)%"
        case (let l?, _):                   return "\(l)%"
        case (_, let r?):                   return "\(r)%"
        default:                            return ""
        }
    }
}

// MARK: - Notification threshold row

struct NotificationThresholdRow: View {
    let device: BatteryDevice
    let id: String
    let editing: Bool
    let updatedAt: Date?
    let showsUpdateAge: Bool
    @ObservedObject private var settings = AppSettings.shared
    @EnvironmentObject private var monitor: DeviceBatteryMonitor

    @State private var orderWhileTyping: [Int]?

    var body: some View {
        let rules = settings.rules(for: device, id: id)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                if editing || rules.contains(where: \.enabled) {
                    Text("Notifications")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                }
                Spacer()
                if device == .mac, let mac = monitor.macBattery {
                    if let mins = mac.minutesToFull {
                        Text("\(formatMinutes(mins)) to full")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else if let mins = mac.minutesToEmpty {
                        Text("\(formatMinutes(mins)) remaining")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    } else if mac.state == .charging || mac.state == .discharging {
                        Text("Calculating…")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                } else if showsUpdateAge || updatedAt != nil {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(BatteryUpdateAge.text(since: updatedAt, at: context.date))
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                }
            }
            let sortedIndices = rules.indices.sorted { lhs, rhs in
                let left = rules[lhs]
                let right = rules[rhs]
                if left.enabled != right.enabled { return left.enabled }
                if left.percent != right.percent { return left.percent < right.percent }
                return lhs < rhs
            }
            if editing {
                HStack(alignment: .top, spacing: 6) {
                    ForEach(orderWhileTyping ?? sortedIndices, id: \.self) { index in
                        ThresholdEditor(rule: rules[index], index: index,
                                        focusChanged: { focused in
                            orderWhileTyping = focused ? sortedIndices : nil
                        }) {
                            settings.setRule($0, at: index, device: device, id: id)
                        }
                    }
                }
            } else {
                HStack(spacing: 6) {
                    ForEach(sortedIndices, id: \.self) { index in
                        let rule = rules[index]
                        if rule.enabled {
                            let symbol = rule.percent == 100 || rule.direction == .equal ? "" : rule.direction.symbol
                            ThresholdToggleButton(label: "\(symbol)\(rule.percent)%", enabled: rule.sendsNotifications) {
                                var updated = rule
                                updated.muted = rule.muted != true
                                settings.setRule(updated, at: index, device: device, id: id)
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: editing) { _ in orderWhileTyping = nil }
        .modifier(IsolatedGeometry())
    }
}

private struct ThresholdEditor: View {
    private enum Mode: Hashable {
        case below, above, equal, none
    }

    let rule: BatteryNotificationRule
    let index: Int
    let focusChanged: (Bool) -> Void
    let update: (BatteryNotificationRule) -> Void
    @State private var percentText = ""
    @State private var editingPercent = false

    private var mode: Mode {
        guard rule.enabled else { return .none }
        switch rule.direction {
        case .below: return .below
        case .above: return .above
        case .equal: return .equal
        }
    }

    var body: some View {
        VStack(spacing: 5) {
            Picker("Notification \(index + 1)", selection: Binding(
                get: { mode },
                set: { (selection: Mode) in
                    var updated = rule
                    updated.enabled = selection != .none
                    updated.muted = false
                    switch selection {
                    case .below: updated.direction = .below
                    case .above: updated.direction = .above
                    case .equal: updated.direction = .equal
                    case .none: break
                    }
                    update(updated)
                }
            )) {
                Text("Above").tag(Mode.above)
                Text("Equal").tag(Mode.equal)
                Text("Below").tag(Mode.below)
                Text("None").tag(Mode.none)
            }
            .pickerStyle(.menu)
            .labelsHidden()

            if mode != .none {
                HStack(spacing: 2) {
                    if rule.percent != 100 || rule.direction == .equal {
                        Text(rule.direction.symbol)
                            .accessibilityHidden(true)
                    }
                    PercentTextField(
                        text: Binding(
                            get: { percentText },
                            set: { text in
                                if text.isEmpty {
                                    percentText = ""
                                } else if text.allSatisfy({ $0.isASCII && $0.isNumber }),
                                          let percent = Int(text), (1...100).contains(percent) {
                                    percentText = String(percent)
                                    var updated = rule
                                    updated.percent = percent
                                    update(updated)
                                }
                            }
                        ),
                        isFocused: $editingPercent,
                        label: "Percentage for notification \(index + 1)"
                    )
                    .frame(minWidth: 24)
                    .frame(height: 18)
                    Text("%").accessibilityHidden(true)
                }
                .font(.system(size: 15))
                .foregroundColor(.black)
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .background(RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(editingPercent ? Color.accentColor : Color.secondary.opacity(0.5)))
                .onAppear { percentText = String(rule.percent) }
            }
        }
        .controlSize(.small)
        .frame(maxWidth: .infinity)
        .onChange(of: rule) { newRule in
            // The ForEach identifies editors by array index; after a re-sort an
            // editor can represent a different rule. Keep the text in sync with
            // the rule it is actually editing.
            if !editingPercent { percentText = String(newRule.percent) }
        }
        .onChange(of: editingPercent) { focused in
            if !focused { percentText = String(rule.percent) }
            focusChanged(focused)
        }
    }
}

private struct PercentTextField: NSViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    let label: String

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField(string: text)
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 15)
        field.textColor = .black
        field.alignment = .right
        field.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byClipping
        field.cell?.isScrollable = true
        field.setAccessibilityLabel(label)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.commit(_:))
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if !context.coordinator.isEditing, field.stringValue != text {
            field.stringValue = text
        }
        if isFocused {
            if field.window != nil, field.currentEditor() == nil {
                DispatchQueue.main.async {
                    if field.window != nil, field.currentEditor() == nil {
                        field.window?.makeFirstResponder(field)
                    }
                }
            }
        } else if field.currentEditor() != nil {
            field.window?.makeFirstResponder(nil)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: PercentTextField
        var isEditing = false

        init(_ parent: PercentTextField) {
            self.parent = parent
        }

        @objc func commit(_ sender: NSTextField) {
            parent.isFocused = false
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            isEditing = true
            parent.isFocused = true
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            let candidate = field.stringValue
            parent.text = candidate
            // The binding rejects invalid values and normalizes leading zeroes.
            if field.stringValue != parent.text {
                field.stringValue = parent.text
                if let editor = field.currentEditor() {
                    editor.selectedRange = NSRange(location: (parent.text as NSString).length, length: 0)
                }
            }
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            isEditing = false
            parent.isFocused = false
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
            if field.stringValue != parent.text { field.stringValue = parent.text }
        }
    }
}

private struct IsolatedGeometry: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.geometryGroup()
        } else {
            content
        }
    }
}

// MARK: - Threshold toggle button

struct ThresholdToggleButton: View {
    let label: String
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 15))
                .foregroundColor(.primary)
                .frame(width: 56, height: 22)
        }
        .buttonStyle(ThresholdButtonStyle(enabled: enabled))
    }
}

struct ThresholdButtonStyle: ButtonStyle {
    let enabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        ThresholdButtonBody(configuration: configuration, enabled: enabled)
    }
}

private struct ThresholdButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let enabled: Bool
    @Environment(\.colorScheme) var colorScheme

    var body: some View {
        if #available(macOS 26, *) {
            if enabled {
                configuration.label
                    .scaleEffect(configuration.isPressed ? 0.94 : 1)
                    .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                    .background {
                        Color.clear
                            .glassEffect(
                                .regular.interactive(),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                    }
            } else {
                configuration.label
                    .opacity(0.4)
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(Color.primary.opacity(0.25), lineWidth: 0.5))
            }
        } else {
            configuration.label
                .background(enabled && colorScheme == .light ? Color.white : Color.clear)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(
                            enabled && colorScheme == .dark
                                ? Color.white
                                : enabled ? Color.primary : Color.primary.opacity(0.2),
                            lineWidth: enabled && colorScheme == .dark ? 0.75 : 0.5
                        )
                )
                .contentShape(Rectangle())
        }
    }
}


// MARK: - Helpers

private func formatMinutes(_ minutes: Int) -> String {
    if minutes <= 1 { return "1 min" }
    let h = minutes / 60
    let m = minutes % 60
    return h > 0 ? "\(h):\(String(format: "%02d", m))" : "0:\(String(format: "%02d", m))"
}

private extension Color {
    init(hex: UInt32) {
        self.init(red:   Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >>  8) & 0xFF) / 255,
                  blue:  Double( hex        & 0xFF) / 255)
    }
}

private func batteryColor(_ level: Int) -> Color {
    switch level {
    case 0...20: return .red
    case 21...40: return .orange
    default:      return Color(hex: 0x57A269)
    }
}
