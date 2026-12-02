import AppIntents

@available(macOS 14.0, *)
struct BatteryDeviceEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation = "Device"
    static var defaultQuery = BatteryDeviceQuery()

    let id: String
    let name: String
    let symbol: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", image: .init(systemName: symbol))
    }
}

@available(macOS 14.0, *)
struct BatteryDeviceQuery: EntityStringQuery {
    func entities(matching string: String) async throws -> [BatteryDeviceEntity] {
        let devices = try await suggestedEntities()
        return devices.filter { string.isEmpty || $0.name.localizedCaseInsensitiveContains(string) }
    }

    func entities(for identifiers: [String]) async throws -> [BatteryDeviceEntity] {
        let devices = WidgetSnapshotStore.read().devices
        return identifiers.map { id in
            if let device = devices.first(where: { $0.id == id }) {
                return BatteryDeviceEntity(id: id, name: device.name, symbol: device.symbol)
            }
            // Preserve a saved selection even while its device is unavailable.
            return BatteryDeviceEntity(id: id, name: "Unavailable device", symbol: "questionmark.circle")
        }
    }

    func suggestedEntities() async throws -> [BatteryDeviceEntity] {
        WidgetSnapshotStore.read().devices.map {
            BatteryDeviceEntity(id: $0.id, name: $0.name, symbol: $0.symbol)
        }
    }
}

@available(macOS 14.0, *)
protocol BatterySelection {
    var selectedDevices: [BatteryDeviceEntity] { get }
}

@available(macOS 14.0, *)
struct SingleBatteryConfiguration: WidgetConfigurationIntent, BatterySelection {
    static var title: LocalizedStringResource = "Battery device"
    static var description = IntentDescription("Choose a device. Leave empty for automatic selection.")

    @Parameter(title: "Device") var device: BatteryDeviceEntity?
    static var parameterSummary: some ParameterSummary {
        Summary {
            \.$device
        }
    }

    var selectedDevices: [BatteryDeviceEntity] { device.map { [$0] } ?? [] }
}

@available(macOS 14.0, *)
struct BatteriesConfiguration: WidgetConfigurationIntent, BatterySelection {
    static var title: LocalizedStringResource = "Battery devices"
    static var description = IntentDescription("Choose devices in display order. Leave empty for automatic selection. The layout determines how many devices fit.")

    @Parameter(title: "Devices", size: .init(min: 0, max: 8)) var devices: [BatteryDeviceEntity]?
    static var parameterSummary: some ParameterSummary {
        Summary {
            \.$devices
        }
    }

    var selectedDevices: [BatteryDeviceEntity] { devices ?? [] }
}

