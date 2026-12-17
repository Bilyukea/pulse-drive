import Foundation
import XCTest
@testable import PulseCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

/// Обязательные сценарии этапа B из ТЗ, которых не было в Lab 0.2: две поездки подряд, остановка короче
/// и длиннее пяти минут, пропажа обоих сигналов, нет датчика уровня и расхода, 12-часовой маршрут.
final class MoreScenarioTests: XCTestCase {
    private let fiveMinutes = TripEngine.Config(stopTimeout: 300)

    func testStopShorterThanFiveMinutesKeepsOneTrip() {
        var sim = TripSimulator(config: fiveMinutes)
        sim.run([.drive(seconds: 300, kmh: 50), .park(seconds: 290), .drive(seconds: 300, kmh: 50), .park(seconds: 320)])
        XCTAssertEqual(sim.finished.count, 1)
    }

    func testStopLongerThanFiveMinutesSplitsTrips() {
        var sim = TripSimulator(config: fiveMinutes)
        sim.run([.drive(seconds: 300, kmh: 50), .park(seconds: 310), .drive(seconds: 300, kmh: 50), .park(seconds: 320)])
        XCTAssertEqual(sim.finished.count, 2)
        XCTAssertEqual(Set(sim.finished.compactMap(\.draft.tripID)).count, 2)
        XCTAssertEqual(sim.finishedKm, 300 * 50 / 3600 * 2, accuracy: 0.1)
    }

    func testTwoFinishedTripsWaitInQueueTogether() throws {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 50), .park(seconds: 200), .drive(seconds: 300, kmh: 50), .park(seconds: 200)])
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("two-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let queue = TripQueue(folder: folder)
        for trip in sim.finished {
            try queue.put(PendingTrip(draft: trip.draft, reason: trip.reason, finishedAt: sim.now, needsOdometer: true))
        }
        XCTAssertEqual(queue.load().trips.count, 2, "новая поездка не перезаписывает ожидающую")
    }

    func testBothSignalsLost() {
        var sim = TripSimulator()
        // Туннель-тупик / подземный паркинг: ни адаптера, ни GPS.
        sim.run([.drive(seconds: 300, kmh: 40), .drive(seconds: 400, kmh: 40, adapter: .disconnected, gps: false)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finished.first?.reason, .adapterSilent)
        // Посчитано только то, что было измерено, без выдумки.
        XCTAssertEqual(sim.finishedKm, 300 * 40 / 3600, accuracy: 0.05)
    }

    func testMissingFuelSensorsAreNotZero() throws {
        var engine = TripEngine()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // Ни расхода воздуха, ни уровня топлива: машина отдаёт только обороты и скорость.
        for second in 0...600 {
            _ = engine.obd(OBDReading(rpm: 2000, speed: 60), at: start.addingTimeInterval(Double(second)))
        }
        let draft = try XCTUnwrap(engine.draft)
        XCTAssertFalse(draft.hasFuel)
        XCTAssertNil(draft.fuelLevelStart)
        XCTAssertEqual(engine.takeBurnedFuel(correction: 1), 0)
        let record = TripRecord(draft: draft, uid: "n", odoEnd: nil)
        XCTAssertNil(record.fuelLiters, "пропуск данных — не нулевой расход")
        XCTAssertNil(record.litersPer100(factor: 1))
        XCTAssertNil(TripSummary(record: record, reason: .engineOff, fuelFactor: 1, fuelPrice: 6.5, save: .saved).cost)
    }

    func testNoOdometerAnswerStillSaves() throws {
        var trip = try XCTUnwrap(TripSimulator.run(.city).finished.first)
        trip.draft.odoStart = nil
        var pending = PendingTrip(draft: trip.draft, reason: trip.reason, finishedAt: Date(), needsOdometer: true)
        XCTAssertFalse(pending.isReady(at: pending.finishedAt.addingTimeInterval(30)))
        XCTAssertTrue(pending.isReady(at: pending.finishedAt.addingTimeInterval(61)), "ждать одометр дольше минуты не будем")
        pending.odometerDone = true
        let record = TripRecord(draft: pending.draft, uid: pending.id, odoEnd: nil)
        XCTAssertEqual(record.distanceKm, record.computedKm, "без одометра — расчётный пробег")
    }

    /// 12 часов за рулём (с короткими остановками): время обработки, пиковая память, точки до и после очистки.
    /// Пороги щедрые (машина CI медленнее телефона); точные числа — в журнале теста и в docs/lab/PLAN.md.
    func testTwelveHourRoute() throws {
        var sim = TripSimulator(config: fiveMinutes)
        sim.persistsDrafts = false
        var steps: [TripSimulator.Step] = []
        for hour in 0..<12 {
            steps.append(.drive(seconds: 1500, kmh: 90))
            steps.append(.drive(seconds: 1500, kmh: hour % 2 == 0 ? 50 : 110))
            steps.append(.park(seconds: 120, adapter: .engineRunning))
            steps.append(.drive(seconds: 480, kmh: 30))
        }
        steps.append(.park(seconds: 400))
        let began = Date()
        sim.run(steps)
        let simulateSeconds = Date().timeIntervalSince(began)
        XCTAssertEqual(sim.finished.count, 1)
        let draft = try XCTUnwrap(sim.finished.first).draft

        let cleanBegan = Date()
        let cleaned = TrackCleaner.clean(draft.track)
        let cleanSeconds = Date().timeIntervalSince(cleanBegan)
        let record = TripRecord(draft: draft, uid: "long", odoEnd: nil)
        let encodeBegan = Date()
        let draftBytes = try JSONEncoder().encode(draft).count
        let encodeSeconds = Date().timeIntervalSince(encodeBegan)

        var usage = rusage()
        #if os(Linux)
        getrusage(__rusage_who_t(RUSAGE_SELF.rawValue), &usage)
        #else
        getrusage(RUSAGE_SELF, &usage)
        #endif
        #if os(Linux)
        let peakMB = Double(usage.ru_maxrss) / 1024
        #else
        let peakMB = Double(usage.ru_maxrss) / 1_048_576
        #endif

        print(String(format: "[12h] км %.1f · секунд поездки %.0f · точек трека %ld → после очистки %ld → в журнале %ld · отсчётов %ld → %ld · черновик %.1f МБ, запись %.2f с, сохранений %ld · прогон %.1f с · очистка %.2f с · пик памяти процесса %.0f МБ",
                     draft.distanceKm, draft.lastAlive.timeIntervalSince(draft.start), draft.track.count, cleaned.count,
                     record.track.count, draft.samples.count, record.samples.count, Double(draftBytes) / 1_048_576,
                     encodeSeconds, sim.draftSaves, simulateSeconds, cleanSeconds, peakMB))
        XCTAssertGreaterThan(draft.distanceKm, 900)
        XCTAssertLessThanOrEqual(record.track.count, TripRecord.trackLimit)
        XCTAssertLessThanOrEqual(record.samples.count, TripRecord.sampleLimit)
        XCTAssertLessThan(cleanSeconds, 5)
        XCTAssertLessThan(peakMB, 1500)
    }
}
