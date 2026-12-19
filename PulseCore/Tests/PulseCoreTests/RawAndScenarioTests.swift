import Foundation
import XCTest
@testable import PulseCore

/// Запись сырых данных, их воспроизведение и сценарии симулятора экрана Lab.
final class RawAndScenarioTests: XCTestCase {
    func testScenariosMatchTheirExpectations() {
        let city = TripSimulator.run(.city)
        XCTAssertEqual(city.finished.count, 1)
        XCTAssertEqual(city.finished.first?.reason, .engineOff)
        XCTAssertEqual(city.finishedKm, 15, accuracy: 0.2)

        let dropout = TripSimulator.run(.adapterDropout)
        XCTAssertEqual(dropout.finished.count, 1)
        let segments = dropout.finished[0].draft.segments ?? []
        XCTAssertEqual(TripSegments.km(segments.filter { $0.source == .gps }), 10, accuracy: 0.3)
        XCTAssertEqual(dropout.finishedKm, 20, accuracy: 0.3)

        let relaunch = TripSimulator.run(.appRelaunch)
        XCTAssertEqual(relaunch.finished.count, 1)
        XCTAssertEqual(relaunch.appRestarts, 1)
        XCTAssertEqual(relaunch.finishedKm, 10, accuracy: 0.3)

        let manual = TripSimulator.run(.manualGPS)
        XCTAssertEqual(manual.finished.first?.reason, .manualStop)
        XCTAssertEqual(manual.finishedKm, 6, accuracy: 0.1)

        let walk = TripSimulator.run(.walkAway)
        XCTAssertEqual(walk.finished.count, 1)
        XCTAssertEqual(walk.finishedKm, 5, accuracy: 0.05)
    }

    func testReplayOfRecordedEventsGivesSameTrips() {
        for scenario in [TripSimulator.Scenario.city, .adapterDropout, .manualGPS, .walkAway] {
            let sim = TripSimulator.run(scenario)
            let replay = TripReplay.run(sim.events, startedAt: sim.startDate, config: TripEngine.Config(stopTimeout: 180))
            XCTAssertEqual(replay.finished.count, sim.finished.count, scenario.rawValue)
            XCTAssertEqual(replay.finished.map(\.reason), sim.finished.map(\.reason), scenario.rawValue)
            XCTAssertEqual(replay.finished.reduce(0) { $0 + $1.draft.distanceKm }, sim.finishedKm, accuracy: 0.01,
                           scenario.rawValue)
            XCTAssertNil(replay.open, scenario.rawValue)
        }
    }

    func testRecorderWritesReadableLog() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("raw-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let sim = TripSimulator.run(.walkAway)
        let recorder = RawTripRecorder(url: url)
        try recorder.start(at: sim.startDate, app: "test")
        XCTAssertTrue(recorder.isRecording)
        for event in sim.events { recorder.append(event) }
        recorder.stop()
        XCTAssertEqual(recorder.eventCount, sim.events.count)

        // Приложение выгрузили посреди строки: оборванная строка пропускается, остальное читается.
        let tail = try FileHandle(forWritingTo: url)
        tail.seekToEndOfFile()
        tail.write(Data("{\"obd\":{\"t\":99".utf8))
        try tail.close()

        let log = try RawTripLog.read(url)
        XCTAssertEqual(log.header.app, "test")
        XCTAssertEqual(log.header.startedAt, sim.startDate)
        XCTAssertEqual(log.events, sim.events)
    }
}
