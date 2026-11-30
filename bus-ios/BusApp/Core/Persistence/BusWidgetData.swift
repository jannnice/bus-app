import Foundation

struct BusWidgetData {
    static let groupIdentifier = "group.com.jannicesuciptono.BusApp"
    static let favoritesKey = "favoriteBusStops"
    static let widgetKind = "FavoriteStopArrivals"

    let defaults: UserDefaults

    static func open() -> Self? {
        guard FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupIdentifier
        ) != nil, let defaults = UserDefaults(suiteName: groupIdentifier) else {
            return nil
        }
        return Self(defaults: defaults)
    }

    func favorites() throws -> [BusStop] {
        guard let data = defaults.data(forKey: Self.favoritesKey) else { return [] }
        return try JSONDecoder().decode([BusStop].self, from: data)
    }

    func snapshot(for stopCode: String) -> BusWidgetSnapshot? {
        let app = appSnapshot(for: stopCode)
        let widget = read(BusWidgetSnapshot.self, key: "widgetSnapshot.v1.\(stopCode)")
        return [app, widget].compactMap { $0 }.max { $0.fetchedAt < $1.fetchedAt }
    }

    func appSnapshot(for stopCode: String) -> BusWidgetSnapshot? {
        read(BusWidgetSnapshot.self, key: "appWidgetSnapshot.v1.\(stopCode)")
    }

    func save(_ snapshot: BusWidgetSnapshot, for stopCode: String, fromApp: Bool) {
        let prefix = fromApp ? "appWidgetSnapshot" : "widgetSnapshot"
        let key = "\(prefix).v1.\(stopCode)"
        if let current = read(BusWidgetSnapshot.self, key: key), current.fetchedAt > snapshot.fetchedAt {
            return
        }
        write(snapshot, key: key)

        // The app and extension each write their own list so one cannot overwrite the other's discoveries.
        if let reportedServices = snapshot.reportedServices {
            let key = serviceCatalogKey(for: stopCode, fromApp: fromApp)
            let previous = defaults.stringArray(forKey: key)
            let known = Set(previous ?? []).union(reportedServices)
            if previous == nil || known.count != previous?.count {
                defaults.set(known.sorted(), forKey: key)
            }
        }
    }

    func knownServices(for stopCode: String) -> [String]? {
        let app = defaults.stringArray(forKey: serviceCatalogKey(for: stopCode, fromApp: true))
        let widget = defaults.stringArray(forKey: serviceCatalogKey(for: stopCode, fromApp: false))
        guard app != nil || widget != nil else { return nil }
        return Set(app ?? []).union(widget ?? []).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
    }

    private func serviceCatalogKey(for stopCode: String, fromApp: Bool) -> String {
        let prefix = fromApp ? "appWidgetServiceCatalog" : "widgetServiceCatalog"
        return "\(prefix).v1.\(stopCode)"
    }

    func attempt(for stopCode: String) -> BusWidgetRefreshAttempt? {
        read(BusWidgetRefreshAttempt.self, key: "widgetAttempt.v1.\(stopCode)")
    }

    func save(_ attempt: BusWidgetRefreshAttempt, for stopCode: String) {
        write(attempt, key: "widgetAttempt.v1.\(stopCode)")
    }

    private func read<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func write(_ value: some Encodable, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: key)
        }
    }
}

struct BusWidgetSnapshot: Codable, Equatable, Sendable {
    static let maximumAge: TimeInterval = 5 * 60

    let fetchedAt: Date
    let arrivals: [BusStopArrivalPreview]
    // Older snapshots omit this field and remain readable during the upgrade.
    let reportedServices: [String]?

    init(response: BusArrivalResponse, fetchedAt: Date) {
        self.fetchedAt = fetchedAt
        arrivals = response.services.flatMap { service in
            service.arrivals.compactMap { prediction -> BusStopArrivalPreview? in
                guard let date = prediction.estimatedArrival, date > fetchedAt else { return nil }
                return BusStopArrivalPreview(serviceNo: service.serviceNo, estimatedArrival: date)
            }
        }.sorted { first, second in
            if first.estimatedArrival == second.estimatedArrival {
                return first.serviceNo.localizedStandardCompare(second.serviceNo) == .orderedAscending
            }
            return first.estimatedArrival < second.estimatedArrival
        }
        reportedServices = response.services.map(\.serviceNo)
    }

    func predictions(at date: Date) -> [BusStopArrivalPreview] {
        guard date < fetchedAt.addingTimeInterval(Self.maximumAge) else { return [] }
        return arrivals.filter { $0.estimatedArrival > date }
    }

    func isExpired(at date: Date) -> Bool {
        date >= fetchedAt.addingTimeInterval(Self.maximumAge)
            || (!arrivals.isEmpty && predictions(at: date).isEmpty)
    }

    func arrivalRows(at date: Date, selectedServices: Set<String>) -> [BusWidgetArrivalRow] {
        let upcoming = predictions(at: date)
        let matching = selectedServices.isEmpty ? upcoming : upcoming.filter {
            selectedServices.contains($0.serviceNo)
        }
        let missing = selectedServices.subtracting(matching.map(\.serviceNo)).sorted {
            $0.localizedStandardCompare($1) == .orderedAscending
        }
        return matching.map(BusWidgetArrivalRow.init) + missing.map {
            BusWidgetArrivalRow(serviceNo: $0, estimatedArrival: nil)
        }
    }
}

struct BusWidgetArrivalRow: Equatable, Sendable {
    let serviceNo: String
    let estimatedArrival: Date?

    init(serviceNo: String, estimatedArrival: Date?) {
        self.serviceNo = serviceNo
        self.estimatedArrival = estimatedArrival
    }

    init(_ preview: BusStopArrivalPreview) {
        self.init(serviceNo: preview.serviceNo, estimatedArrival: preview.estimatedArrival)
    }
}

struct BusWidgetRefreshAttempt: Codable, Sendable {
    let startedAt: Date
    let failure: BusWidgetRefreshFailure?
}

enum BusWidgetRefreshFailure: String, Codable, Sendable {
    case offline, unavailable, authentication, rateLimited, configuration

    init(error: Error) {
        switch error {
        case BackendAPIError.server(statusCode: 401, message: _),
             BackendAPIError.server(statusCode: 403, message: _):
            self = .authentication
        case BackendAPIError.server(statusCode: 429, message: _):
            self = .rateLimited
        case let error as URLError where error.code == .notConnectedToInternet
            || error.code == .networkConnectionLost:
            self = .offline
        default:
            self = .unavailable
        }
    }

    var retryDelay: TimeInterval {
        switch self {
        case .authentication, .configuration: 60 * 60
        case .offline, .unavailable, .rateLimited: 30 * 60
        }
    }
}
