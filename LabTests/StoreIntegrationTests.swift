import Foundation
import SwiftData
import XCTest

/// База SwiftData на симуляторе iOS: поездка из очереди записывается, переживает перезапуск
/// и не задваивается; во временную базу поездки не пишутся (B1, B2).
@MainActor
final class StoreIntegrationTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("lab-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var storeURL: URL { folder.appendingPathComponent("test.store") }

    private func openStore() throws -> Store {
        let configuration = ModelConfiguration(schema: Store.schema, url: storeURL, cloudKitDatabase: .none)
        return Store(container: try ModelContainer(for: Store.schema, configurations: [configuration]), mode: .local, problem: nil)
    }

    private func finished(_ scenario: TripSimulator.Scenario) -> PendingTrip {
        let sim = TripSimulator.run(scenario)
        let trip = sim.finished[0]
        return PendingTrip(draft: trip.draft, reason: trip.reason, finishedAt: sim.now, needsOdometer: false)
    }

    func testTripFromQueueIsStoredAndSurvivesRelaunch() throws {
        let queue = TripQueue(folder: folder.appendingPathComponent("queue"))
        let pending = finished(.adapterDropout)
        try queue.put(pending)
        do {
            let store = try openStore()
            let outcome = TripCommit.commit(pending, queue: queue, journal: SwiftDataJournal(store: store), minKm: 0.3)
            guard case .inserted = outcome else { return XCTFail("поездка не записана: \(outcome)") }
        }
        XCTAssertTrue(queue.load().trips.isEmpty)

        // «Перезапуск»: новая база с тем же файлом.
        let reopened = try openStore()
        let trips = try reopened.container.mainContext.fetch(FetchDescriptor<CarTrip>())
        XCTAssertEqual(trips.count, 1)
        let trip = try XCTUnwrap(trips.first)
        XCTAssertEqual(trip.uid, pending.id)
        XCTAssertEqual(trip.distanceKm, 20, accuracy: 0.3)
        XCTAssertEqual(TripSegments.km(trip.segments.filter { $0.source == .gps }), 10, accuracy: 0.3)
        XCTAssertFalse(trip.track.isEmpty)
        XCTAssertFalse(trip.samples.isEmpty)
    }

    func testRepeatedCommitDoesNotDuplicateTrip() throws {
        let store = try openStore()
        let queue = TripQueue(folder: folder.appendingPathComponent("queue"))
        let pending = finished(.city)
        let journal = SwiftDataJournal(store: store)
        try queue.put(pending)
        _ = TripCommit.commit(pending, queue: queue, journal: journal, minKm: 0.3)
        try queue.put(pending)
        XCTAssertEqual(TripCommit.commit(pending, queue: queue, journal: journal, minKm: 0.3), .alreadyStored)
        XCTAssertEqual(try store.container.mainContext.fetchCount(FetchDescriptor<CarTrip>()), 1)
    }

    func testTemporaryStoreKeepsTripInQueue() throws {
        let memory = ModelConfiguration(schema: Store.schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        let store = Store(container: try ModelContainer(for: Store.schema, configurations: [memory]), mode: .memory,
                          problem: "тест")
        let queue = TripQueue(folder: folder.appendingPathComponent("queue"))
        let pending = finished(.city)
        try queue.put(pending)
        guard case .failed = TripCommit.commit(pending, queue: queue, journal: SwiftDataJournal(store: store), minKm: 0.3) else {
            return XCTFail("во временную базу писать нельзя")
        }
        XCTAssertEqual(try store.container.mainContext.fetchCount(FetchDescriptor<CarTrip>()), 0)
        XCTAssertEqual(queue.load().trips.count, 1, "поездка ждёт в очереди")
    }

    func testMergeInStoreKeepsBothSources() throws {
        let store = try openStore()
        let context = store.container.mainContext
        let journal = SwiftDataJournal(store: store)
        let queue = TripQueue(folder: folder.appendingPathComponent("queue"))
        _ = TripCommit.commit(finished(.city), queue: queue, journal: journal, minKm: 0.3)
        _ = TripCommit.commit(finished(.manualGPS), queue: queue, journal: journal, minKm: 0.3)
        let trips = try context.fetch(FetchDescriptor<CarTrip>(sortBy: [SortDescriptor(\.start)]))
        XCTAssertEqual(trips.count, 2)
        let total = trips.reduce(0) { $0 + $1.distanceKm }
        // Обе поездки сценариев начинаются в один момент — для склейки сдвигаем вторую на час.
        trips[1].start = trips[0].end.addingTimeInterval(3600)
        trips[1].end = trips[1].start.addingTimeInterval(600)
        trips[0].fill(from: trips[0].record.merged(with: trips[1].record))
        context.delete(trips[1])
        try context.save()
        let merged = try XCTUnwrap(try context.fetch(FetchDescriptor<CarTrip>()).first)
        XCTAssertEqual(merged.distanceKm, total, accuracy: 0.01)
        XCTAssertTrue(merged.fuelIsPartial)
    }
}
