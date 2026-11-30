import AppIntents
import Foundation

struct FavoriteStopEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bus Stop"
    static let defaultQuery = FavoriteStopQuery()

    let id: String
    let name: String
    let road: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(id) · \(road)")
    }

    init(stop: BusStop) {
        id = stop.stopCode
        name = stop.description
        road = stop.roadName
    }
}

struct FavoriteStopQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [FavoriteStopEntity] {
        let favorites = try await suggestedEntities()
        return identifiers.compactMap { id in favorites.first { $0.id == id } }
    }

    func suggestedEntities() async throws -> [FavoriteStopEntity] {
        let stops = try BusWidgetData.open()?.favorites() ?? []
        var seen: Set<String> = []
        return stops.filter { seen.insert($0.stopCode).inserted }.map(FavoriteStopEntity.init)
    }
}

struct FavoriteStopWidgetConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Favourite Bus Stop"
    static let description = IntentDescription("Choose a favourite stop to see its next arrivals.")

    @Parameter(title: "Favourite Stop")
    var stop: FavoriteStopEntity?

    @Parameter(title: "Services", description: "Leave empty to show arrivals from all services at this stop.")
    var services: [WidgetBusServiceEntity]?

    static var parameterSummary: some ParameterSummary {
        Summary("Show arrivals at \(\.$stop)") {
            \.$services
        }
    }
}

struct WidgetBusServiceEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Bus Service"
    static let defaultQuery = WidgetBusServiceQuery()

    let stopCode: String
    let serviceNo: String

    var id: String { "\(stopCode):\(serviceNo)" }
    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(serviceNo)") }

    init?(stopCode: String, serviceNo: String) {
        guard BusWidgetLink.arrivals(stopCode).url != nil,
              (1...5).contains(serviceNo.utf8.count),
              serviceNo.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) })
        else { return nil }
        self.stopCode = stopCode
        self.serviceNo = serviceNo
    }

    init?(id: String) {
        let fields = id.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2 else { return nil }
        self.init(stopCode: String(fields[0]), serviceNo: String(fields[1]))
    }
}

struct WidgetBusServiceQuery: EntityQuery {
    @IntentParameterDependency<FavoriteStopWidgetConfiguration>(\.$stop)
    private var configuration

    func entities(for identifiers: [String]) async throws -> [WidgetBusServiceEntity] {
        // Resolve a saved choice even when the service has no current predictions.
        identifiers.compactMap(WidgetBusServiceEntity.init(id:))
    }

    func suggestedEntities() async throws -> [WidgetBusServiceEntity] {
        guard let stopCode = configuration?.stop.id, let data = BusWidgetData.open() else { return [] }
        if data.knownServices(for: stopCode) == nil {
            await WidgetArrivalLoader.shared.refresh(stopCode: stopCode, manual: true)
        }
        let numbers = data.knownServices(for: stopCode)
            ?? data.snapshot(for: stopCode)?.arrivals.map(\.serviceNo)
            ?? []
        return numbers.compactMap { WidgetBusServiceEntity(stopCode: stopCode, serviceNo: $0) }
    }
}

struct RefreshWidgetArrivalsIntent: AppIntent {
    static let title: LocalizedStringResource = "Refresh Arrivals"
    static let isDiscoverable = false

    @Parameter(title: "Stop Code")
    var stopCode: String

    init() {}

    init(stopCode: String) {
        self.stopCode = stopCode
    }

    func perform() async throws -> some IntentResult {
        await WidgetArrivalLoader.shared.refresh(stopCode: stopCode, manual: true)
        return .result()
    }
}
