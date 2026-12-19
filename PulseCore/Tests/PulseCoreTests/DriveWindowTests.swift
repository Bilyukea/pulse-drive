import Foundation
import XCTest
@testable import PulseCore

/// B7 (замечание владельца 17.12.2026): поездка — только от пуска двигателя до его остановки.
/// Путь пешком к машине и от неё не входит ни во время, ни в пробег, ни в трек, ни в журнал скорости.
final class DriveWindowTests: XCTestCase {
    private func duration(_ draft: TripDraft) -> Double { draft.lastAlive.timeIntervalSince(draft.start) }

    /// Широта точки, где машина остановилась после `seconds` секунд езды со скоростью `kmh` от точки 0°.
    private func lat(afterMeters meters: Double) -> Double { meters / TripSimulator.metersPerDegree }

    func testAutoTripEndsWhereEngineWasSwitchedOff() throws {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60), .park(seconds: 10),
                 .drive(seconds: 400, kmh: 5, adapter: .disconnected)])
        let trip = try XCTUnwrap(sim.finished.first).draft
        XCTAssertEqual(duration(trip), 300, accuracy: 1.5)
        XCTAssertEqual(trip.distanceKm, 5, accuracy: 0.05)
        // Трек заканчивается у машины, а не там, куда владелец ушёл пешком (≈ 550 м дальше).
        let carLat = lat(afterMeters: 5000)
        XCTAssertEqual(try XCTUnwrap(trip.track.last).lat, carLat, accuracy: lat(afterMeters: 30))
        XCTAssertLessThanOrEqual(try XCTUnwrap(trip.track.last).t, duration(trip) + 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trip.samples.last).t, duration(trip) + 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trip.speeds.last).t, duration(trip) + 1)
    }

    func testManualTripStartedOnTheWayToTheCar() throws {
        var sim = TripSimulator()
        // Навигатор запущен по дороге к машине: 2 минуты пешком, минута у машины, 10 минут езды,
        // стоянка, 3 минуты пешком от машины, и только потом «Завершить».
        sim.run([.startManual,
                 .drive(seconds: 120, kmh: 5, adapter: .disconnected),
                 .park(seconds: 60, adapter: .disconnected),
                 .drive(seconds: 600, kmh: 36, adapter: .disconnected),
                 .park(seconds: 30, adapter: .disconnected),
                 .drive(seconds: 180, kmh: 5, adapter: .disconnected),
                 .stop])
        let trip = try XCTUnwrap(sim.finished.first).draft
        XCTAssertEqual(trip.distanceKm, 6, accuracy: 0.1, "пешие 400 м не засчитаны")
        XCTAssertEqual(duration(trip), 600, accuracy: 5, "время — только езда")
        // Поездка начинается у машины: её начало сдвинуто на время пешком и стоянки.
        XCTAssertEqual(trip.start.timeIntervalSince(sim.startDate), 180, accuracy: 3)
        XCTAssertEqual(try XCTUnwrap(trip.track.first).lat, lat(afterMeters: 120 * 5 / 3.6), accuracy: lat(afterMeters: 15))
        XCTAssertEqual(try XCTUnwrap(trip.track.last).lat, lat(afterMeters: 120 * 5 / 3.6 + 6000), accuracy: lat(afterMeters: 30))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(trip.track.first).t, 0)
        XCTAssertLessThanOrEqual(try XCTUnwrap(trip.samples.last).t, duration(trip) + 1)
    }

    func testManualTripWithAdapterUsesEngineTimes() throws {
        var sim = TripSimulator()
        // Ручная запись, адаптер на связи: сели, завели через минуту, 5 минут езды, заглушили, «Закончить» через 2 минуты.
        sim.run([.startManual,
                 .park(seconds: 60, adapter: .engineOff),
                 .drive(seconds: 300, kmh: 50),
                 .park(seconds: 120, adapter: .engineOff),
                 .stop])
        let trip = try XCTUnwrap(sim.finished.first).draft
        XCTAssertEqual(duration(trip), 300, accuracy: 2)
        XCTAssertEqual(trip.start.timeIntervalSince(sim.startDate), 61, accuracy: 2)
        XCTAssertEqual(trip.distanceKm, 300 * 50 / 3600, accuracy: 0.05)
    }

    func testStopWhileEngineRunsEndsNow() throws {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 40), .park(seconds: 30, adapter: .engineRunning), .stop])
        let trip = try XCTUnwrap(sim.finished.first).draft
        XCTAssertEqual(duration(trip), 330, accuracy: 2, "двигатель работал до нажатия — время до нажатия")
    }
}
