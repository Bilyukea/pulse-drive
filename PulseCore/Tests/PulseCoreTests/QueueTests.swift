import Foundation
import XCTest
@testable import PulseCore

/// B1 и B2: законченная поездка не теряется, пока журнал не подтвердил запись, и не записывается дважды.
final class QueueTests: XCTestCase {
    /// Журнал в памяти; может «сломаться», как база, которая не открылась или не сохранилась.
    final class FakeJournal: TripJournal {
        struct Broken: Error {}
        var records: [String: TripRecord] = [:]
        var broken = false

        func insertIfAbsent(_ record: TripRecord) throws -> Bool {
            if broken { throw Broken() }
            if records[record.uid] != nil { return false }
            records[record.uid] = record
            return true
        }
    }

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("pulsecore-queue-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func finishedTrip(km: Double = 10) -> PendingTrip {
        var sim = TripSimulator()
        sim.run([.drive(seconds: Int(km * 60), kmh: 60), .park(seconds: 200)])
        let finished = sim.finished[0]
        return PendingTrip(draft: finished.draft, reason: finished.reason, finishedAt: sim.now, needsOdometer: false)
    }

    func testTripWaitsInQueueWhileJournalIsBroken() throws {
        let queue = TripQueue(folder: folder)
        let journal = FakeJournal()
        journal.broken = true
        let trip = finishedTrip()
        try queue.put(trip)

        guard case .failed = TripCommit.commit(trip, queue: queue, journal: journal, minKm: 0.3) else {
            return XCTFail("запись должна не удаться")
        }
        let waiting = queue.load().trips
        XCTAssertEqual(waiting.count, 1, "поездка осталась в очереди")
        XCTAssertEqual(waiting.first?.attempts, 1)
        XCTAssertNotNil(waiting.first?.lastError)

        journal.broken = false
        guard case let .inserted(record) = TripCommit.commit(waiting[0], queue: queue, journal: journal, minKm: 0.3) else {
            return XCTFail("со второй попытки поездка записывается")
        }
        XCTAssertEqual(record.uid, trip.id)
        XCTAssertEqual(record.distanceKm, 10, accuracy: 0.1)
        XCTAssertTrue(queue.load().trips.isEmpty)
    }

    func testRepeatedCommitDoesNotDuplicate() throws {
        let queue = TripQueue(folder: folder)
        let journal = FakeJournal()
        let trip = finishedTrip()
        try queue.put(trip)
        XCTAssertEqual(TripCommit.commit(trip, queue: queue, journal: journal, minKm: 0.3).isInserted, true)
        // Приложение упало после записи, но до удаления файла: файл вернулся.
        try queue.put(trip)
        XCTAssertEqual(TripCommit.commit(trip, queue: queue, journal: journal, minKm: 0.3), .alreadyStored)
        XCTAssertEqual(journal.records.count, 1)
        XCTAssertTrue(queue.load().trips.isEmpty)
    }

    func testFuelPriceAtTripTimeIsStored() throws {
        let queue = TripQueue(folder: folder)
        let journal = FakeJournal()
        var trip = finishedTrip()
        trip.fuelPrice = 6.29
        try queue.put(trip)
        guard case let .inserted(record) = TripCommit.commit(queue.load().trips[0], queue: queue, journal: journal, minKm: 0.3) else {
            return XCTFail("не записана")
        }
        XCTAssertEqual(record.fuelPrice, 6.29)
    }

    func testQueueSurvivesRelaunch() throws {
        let trip = finishedTrip(km: 3)
        try TripQueue(folder: folder).put(trip)
        let reopened = TripQueue(folder: folder).load()
        XCTAssertEqual(reopened.trips.count, 1)
        XCTAssertEqual(reopened.trips[0].id, trip.id)
        XCTAssertEqual(reopened.trips[0].draft.distanceKm, trip.draft.distanceKm, accuracy: 1e-9)
        XCTAssertEqual(reopened.trips[0].draft.track, trip.draft.track)
    }

    func testShortTripIsDroppedWithoutJournal() throws {
        let queue = TripQueue(folder: folder)
        let journal = FakeJournal()
        let trip = finishedTrip(km: 0.1)
        try queue.put(trip)
        XCTAssertEqual(TripCommit.commit(trip, queue: queue, journal: journal, minKm: 0.3), .tooShort)
        XCTAssertTrue(journal.records.isEmpty)
        XCTAssertTrue(queue.load().trips.isEmpty)
    }

    func testUnreadableFileIsKeptAndCounted() throws {
        let queue = TripQueue(folder: folder)
        try queue.put(finishedTrip(km: 2))
        try Data("не JSON".utf8).write(to: folder.appendingPathComponent("trip-broken.json"))
        let loaded = queue.load()
        XCTAssertEqual(loaded.trips.count, 1)
        XCTAssertEqual(loaded.unreadable, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("trip-broken.json").path))
    }

    func testOdometerWaitIsBounded() {
        var trip = finishedTrip(km: 2)
        trip.odometerDone = false
        XCTAssertFalse(trip.isReady(at: trip.finishedAt.addingTimeInterval(10)))
        XCTAssertTrue(trip.isReady(at: trip.finishedAt.addingTimeInterval(61)))
    }

    func testEveryTripKeepsItsOwnID() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 50), .park(seconds: 200), .drive(seconds: 300, kmh: 50), .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 2)
        let ids = sim.finished.compactMap(\.draft.tripID)
        XCTAssertEqual(Set(ids).count, 2)
    }
}

private extension TripCommit.Outcome {
    var isInserted: Bool {
        if case .inserted = self { return true }
        return false
    }
}
