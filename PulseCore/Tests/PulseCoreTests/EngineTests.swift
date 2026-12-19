import Foundation
import XCTest
@testable import PulseCore

/// Жизненный цикл поездки в движке — то, что уже работает в версии 1.7 и должно работать дальше.
final class EngineTests: XCTestCase {
    func testAutoTripEndsAfterEngineOff() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 600, kmh: 60), .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finished.first?.reason, .engineOff)
        XCTAssertEqual(sim.finishedKm, 10, accuracy: 0.1)
        XCTAssertFalse(sim.engine.isRecording)
    }

    func testShortStopDoesNotSplitTrip() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60), .park(seconds: 100), .drive(seconds: 300, kmh: 60), .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finishedKm, 10, accuracy: 0.1)
    }

    func testNoTripWithoutEngine() {
        var sim = TripSimulator()
        sim.run([.park(seconds: 600)])
        XCTAssertTrue(sim.finished.isEmpty)
        XCTAssertFalse(sim.engine.isRecording)
    }

    func testManualTripEndsOnlyByStop() {
        var sim = TripSimulator()
        sim.run([.startManual, .drive(seconds: 300, kmh: 36, adapter: .disconnected),
                 .park(seconds: 900, adapter: .disconnected)])
        XCTAssertTrue(sim.finished.isEmpty, "ручная запись сама не заканчивается")
        XCTAssertTrue(sim.engine.isManual)
        sim.run(.stop)
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finished.first?.reason, .manualStop)
        XCTAssertEqual(sim.finishedKm, 3, accuracy: 0.1)
        XCTAssertFalse(sim.finished[0].draft.hasObdSpeed)
    }

    func testStaleDraftIsClosedOnRelaunch() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60), .appKilled(seconds: 600, kmh: 0)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finished.first?.reason, .recovered)
    }

    func testDraftIsSavedPeriodically() {
        var sim = TripSimulator()
        sim.run(.drive(seconds: 100, kmh: 50))
        let saved = sim.savedDraft.flatMap { try? JSONDecoder().decode(TripDraft.self, from: $0) }
        XCTAssertNotNil(saved)
        XCTAssertGreaterThan(saved?.samples.count ?? 0, 60, "черновик на диске не старше 30–40 секунд")
    }
}
