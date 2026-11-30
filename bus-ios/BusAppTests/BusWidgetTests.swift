import Foundation
import XCTest
@testable import BusApp

@MainActor
final class BusWidgetTests: XCTestCase {
    private let stop = BusStop(
        stopCode: "01012", roadName: "Victoria St", description: "Hotel Grand Pacific",
        latitude: 1.29685, longitude: 103.853
    )
    private let now = Date(timeIntervalSince1970: 2_000_000_000)

    func testFavoriteMigrationPreservesOrderAndDoesNotRestoreDeletedFavorites() throws {
        let legacySuite = "widget-tests.legacy.\(UUID())"
        let sharedSuite = "widget-tests.shared.\(UUID())"
        let legacy = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        let shared = try XCTUnwrap(UserDefaults(suiteName: sharedSuite))
        defer {
            legacy.removePersistentDomain(forName: legacySuite)
            shared.removePersistentDomain(forName: sharedSuite)
        }
        let second = BusStop(stopCode: "01013", roadName: "Victoria St", description: "Second stop",
                             latitude: 1.297, longitude: 103.853)
        let ordered = [second, stop]
        try UserDefaultsFavoriteBusStopStorage(userDefaults: legacy).save(ordered)

        UserDefaultsFavoriteBusStopStorage.migrateFavorites(from: legacy, to: shared)
        let data = BusWidgetData(defaults: shared)
        XCTAssertEqual(try data.favorites(), ordered)

        try UserDefaultsFavoriteBusStopStorage(userDefaults: shared).save([])
        UserDefaultsFavoriteBusStopStorage.migrateFavorites(from: legacy, to: shared)
        XCTAssertEqual(try data.favorites(), [])
        XCTAssertEqual(try UserDefaultsFavoriteBusStopStorage(userDefaults: legacy).load(), ordered)
    }

    func testDeepLinkRoundTripsStopCodeAndRejectsMalformedPaths() throws {
        let route = BusWidgetLink.arrivals(stop.stopCode)
        XCTAssertEqual(BusWidgetLink(url: try XCTUnwrap(route.url)), route)
        XCTAssertEqual(BusWidgetLink(url: try XCTUnwrap(BusWidgetLink.favorites.url)), .favorites)
        for value in ["https://arrivals/01012", "busapp://arrivals/01012/extra",
                      "busapp://arrivals/1012", "busapp://arrivals/01012?extra=1"] {
            XCTAssertNil(BusWidgetLink(url: try XCTUnwrap(URL(string: value))))
        }
    }

    func testSnapshotSkipsPastPredictionsAndExpires() {
        let predictions = [-20.0, 60.0, 600.0].map { seconds in
            BusArrivalPrediction(originCode: stop.stopCode, destinationCode: stop.stopCode,
                                 estimatedArrival: now.addingTimeInterval(seconds), monitored: true,
                                 latitude: nil, longitude: nil, visitNumber: nil,
                                 load: .unknown, wheelchairAccessible: false, type: .unknown)
        }
        let response = BusArrivalResponse(stopCode: stop.stopCode, services: [
            BusServiceArrival(serviceNo: "7", operator: "SBST", arrivals: Array(predictions.prefix(2))),
            BusServiceArrival(serviceNo: "2", operator: "SBST", arrivals: [predictions[2]])
        ])
        let snapshot = BusWidgetSnapshot(response: response, fetchedAt: now)
        XCTAssertEqual(snapshot.arrivals.map(\.serviceNo), ["7", "2"])
        XCTAssertEqual(snapshot.predictions(at: now.addingTimeInterval(90)).map(\.serviceNo), ["2"])
        XCTAssertTrue(snapshot.isExpired(at: now.addingTimeInterval(300)))
        XCTAssertTrue(snapshot.predictions(at: now.addingTimeInterval(300)).isEmpty)
    }

    func testServiceFilterKeepsSlowerMatchesAndDoesNotCapSelectedServices() {
        let response = BusArrivalResponse(stopCode: stop.stopCode, services: (1...7).map { index in
            makeService("\(index)", arrivingIn: Double(index) * 60)
        })
        let snapshot = BusWidgetSnapshot(response: response, fetchedAt: now)

        XCTAssertEqual(snapshot.arrivalRows(at: now, selectedServices: []).prefix(4).map(\.serviceNo),
                       ["1", "2", "3", "4"])
        let selected = snapshot.arrivalRows(at: now, selectedServices: ["2", "4", "5", "6", "7", "107M"])
        XCTAssertEqual(selected.map(\.serviceNo), ["2", "4", "5", "6", "7", "107M"])
        XCTAssertNil(selected.last?.estimatedArrival)
        XCTAssertEqual(snapshot.arrivalRows(at: now, selectedServices: ["6", "7"]).map(\.serviceNo), ["6", "7"])
    }

    func testWidgetRanksIndividualBusesAndCanFillEverySlotWithOneService() {
        let response = BusArrivalResponse(stopCode: stop.stopCode, services: [
            makeService("13", arrivingIn: 480, 60, 180, 300),
            makeService("107", arrivingIn: 120),
            makeService("2", arrivingIn: 45)
        ])
        let snapshot = BusWidgetSnapshot(response: response, fetchedAt: now)

        let selected = snapshot.arrivalRows(at: now, selectedServices: ["13"])
        XCTAssertEqual(selected.prefix(2).map(\.serviceNo), ["13", "13"])
        XCTAssertEqual(selected.prefix(4).map(\.serviceNo), ["13", "13", "13", "13"])
        XCTAssertEqual(selected.compactMap(\.estimatedArrival), [60, 180, 300, 480].map(now.addingTimeInterval))
        XCTAssertEqual(snapshot.arrivalRows(at: now, selectedServices: ["13", "107"]).prefix(4).map(\.serviceNo),
                       ["13", "107", "13", "13"])
    }

    func testWidgetKeepsSeparateBusesWithTheSameEstimate() {
        let response = BusArrivalResponse(stopCode: stop.stopCode, services: [
            makeService("13", arrivingIn: 60, 60, 180),
            makeService("15")
        ])
        let snapshot = BusWidgetSnapshot(response: response, fetchedAt: now)

        let rows = snapshot.arrivalRows(at: now, selectedServices: ["13", "15"])
        XCTAssertEqual(rows.map(\.serviceNo), ["13", "13", "13", "15"])
        XCTAssertEqual(rows[0].estimatedArrival, rows[1].estimatedArrival)
        XCTAssertNil(rows.last?.estimatedArrival)
    }

    func testServiceCatalogRemembersServicesFromBothProcessesWithoutPredictions() throws {
        let suite = "widget-tests.catalog.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let data = BusWidgetData(defaults: defaults)
        XCTAssertNil(data.knownServices(for: stop.stopCode))

        let app = BusArrivalResponse(stopCode: stop.stopCode, services: [makeService("107M"), makeService("15")])
        let widget = BusArrivalResponse(stopCode: stop.stopCode, services: [makeService("2", arrivingIn: 60)])
        let empty = BusArrivalResponse(stopCode: stop.stopCode, services: [])
        data.save(.init(response: app, fetchedAt: now), for: stop.stopCode, fromApp: true)
        data.save(.init(response: widget, fetchedAt: now), for: stop.stopCode, fromApp: false)
        data.save(.init(response: empty, fetchedAt: now.addingTimeInterval(60)), for: stop.stopCode, fromApp: true)

        XCTAssertEqual(data.knownServices(for: stop.stopCode), ["2", "15", "107M"])
        XCTAssertNil(data.knownServices(for: "01013"))
    }

    func testLegacySnapshotRemainsReadableWithoutServiceCatalog() throws {
        struct LegacySnapshot: Encodable {
            let fetchedAt: Date
            let arrivals: [BusStopArrivalPreview]
        }
        let legacy = LegacySnapshot(fetchedAt: now, arrivals: [
            BusStopArrivalPreview(serviceNo: "15", estimatedArrival: now.addingTimeInterval(60))
        ])
        let data = try JSONEncoder().encode(legacy)
        let snapshot = try JSONDecoder().decode(BusWidgetSnapshot.self, from: data)

        XCTAssertNil(snapshot.reportedServices)
        XCTAssertEqual(snapshot.arrivalRows(at: now, selectedServices: []).map(\.serviceNo), ["15"])
    }

    func testSavedServiceResolvesWithoutConsultingLiveArrivals() async throws {
        let service = try XCTUnwrap(WidgetBusServiceEntity(stopCode: stop.stopCode, serviceNo: "107M"))
        let otherStop = try XCTUnwrap(WidgetBusServiceEntity(stopCode: "01013", serviceNo: "107M"))
        XCTAssertNotEqual(service.id, otherStop.id)

        let entities = try await WidgetBusServiceQuery().entities(for: [service.id, "invalid:15"])
        XCTAssertEqual(entities.map(\.id), [service.id])
    }

    func testManualRefreshFailureKeepsCachedSnapshotAndTimelineSkipsDuplicateRequest() async throws {
        let suite = "widget-tests.refresh.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try UserDefaultsFavoriteBusStopStorage(userDefaults: defaults).save([stop])
        let data = BusWidgetData(defaults: defaults)
        let cached = BusWidgetSnapshot(response: .init(stopCode: stop.stopCode, services: []),
                                       fetchedAt: now.addingTimeInterval(-90))
        data.save(cached, for: stop.stopCode, fromApp: true)

        let client = OfflineArrivalsClient()
        let date = now
        let loader = WidgetArrivalLoader(client: client, openData: {
            UserDefaults(suiteName: suite).map { BusWidgetData(defaults: $0) }
        }, now: { date })
        await loader.refresh(stopCode: stop.stopCode, manual: true)
        await loader.refresh(stopCode: stop.stopCode, manual: false)
        await loader.refresh(stopCode: stop.stopCode, manual: true)

        let calls = await client.calls
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(data.snapshot(for: stop.stopCode), cached)
        XCTAssertEqual(data.attempt(for: stop.stopCode)?.failure, .offline)
    }

    private func makeService(_ number: String, arrivingIn seconds: TimeInterval...) -> BusServiceArrival {
        let arrivals = seconds.map { seconds in
            BusArrivalPrediction(originCode: stop.stopCode, destinationCode: stop.stopCode,
                                 estimatedArrival: now.addingTimeInterval(seconds), monitored: true,
                                 latitude: nil, longitude: nil, visitNumber: nil,
                                 load: .unknown, wheelchairAccessible: false, type: .unknown)
        }
        return BusServiceArrival(serviceNo: number, operator: "SBST", arrivals: arrivals)
    }
}

private actor OfflineArrivalsClient: BusArrivalAPIClient {
    private(set) var calls = 0

    func arrivals(for stopCode: String) async throws -> BusArrivalResponse {
        calls += 1
        throw URLError(.notConnectedToInternet)
    }
}
