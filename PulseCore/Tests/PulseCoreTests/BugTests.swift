import Foundation
import XCTest
@testable import PulseCore

/// Ошибки B3–B6 из аудита (docs/lab/PLAN.md). Тесты описывают правильное поведение;
/// до исправлений они падают — так видно, что ошибка воспроизведена.

// MARK: - B3: склейка поездок с разными источниками пробега

final class B3MergeTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func gpsOnlyTrip(km: Double) -> TripRecord {
        var trip = TripRecord(uid: "a", start: base, end: base.addingTimeInterval(900))
        trip.distanceGpsKm = km
        trip.gpsOnly = true
        return trip
    }

    private func obdTrip(km: Double, gpsKm: Double, fuel: Double) -> TripRecord {
        var trip = TripRecord(uid: "b", start: base.addingTimeInterval(1200), end: base.addingTimeInterval(2400))
        trip.distanceObdKm = km
        trip.distanceGpsKm = gpsKm
        trip.fuelLiters = fuel
        return trip
    }

    func testGpsTripThenObdTripKeepsBothDistances() {
        let merged = gpsOnlyTrip(km: 10).merged(with: obdTrip(km: 20, gpsKm: 19.6, fuel: 1.6))
        XCTAssertEqual(merged.distanceKm, 30, accuracy: 0.01)
    }

    func testObdTripThenGpsTripKeepsBothDistances() {
        var second = gpsOnlyTrip(km: 10)
        second.start = base.addingTimeInterval(3000)
        second.end = base.addingTimeInterval(3900)
        var first = obdTrip(km: 20, gpsKm: 19.6, fuel: 1.6)
        first.start = base
        first.end = base.addingTimeInterval(1200)
        XCTAssertEqual(first.merged(with: second).distanceKm, 30, accuracy: 0.01)
    }

    func testFuelPer100UsesOnlyMeasuredDistance() {
        let merged = gpsOnlyTrip(km: 10).merged(with: obdTrip(km: 20, gpsKm: 19.6, fuel: 1.6))
        // 1,6 л измерены на 20 км; участок по GPS без расхода не должен «разбавлять» средний расход.
        XCTAssertEqual(merged.litersPer100(factor: 1) ?? 0, 8, accuracy: 0.01)
        XCTAssertTrue(merged.fuelIsPartial)
    }

    func testThreeTripsMergeInAnyOrder() {
        var a = obdTrip(km: 5, gpsKm: 5, fuel: 0.4)
        a.start = base
        a.end = base.addingTimeInterval(600)
        var b = gpsOnlyTrip(km: 7)
        b.start = base.addingTimeInterval(700)
        b.end = base.addingTimeInterval(1300)
        var c = obdTrip(km: 3, gpsKm: 3.1, fuel: 0.3)
        c.start = base.addingTimeInterval(1400)
        c.end = base.addingTimeInterval(1800)
        XCTAssertEqual(a.merged(with: b).merged(with: c).distanceKm, 15, accuracy: 0.01)
    }
}

// MARK: - B4: адаптер пропал, а машина едет

final class B4GpsContinuityTests: XCTestCase {
    func testAdapterDropoutWhileDrivingKeepsOneTrip() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60),
                 .drive(seconds: 600, kmh: 60, adapter: .disconnected),
                 .drive(seconds: 300, kmh: 60),
                 .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 1, "одна поездка, а не две")
        XCTAssertEqual(sim.finishedKm, 20, accuracy: 0.3, "участок без адаптера посчитан по GPS")
    }

    func testAdapterNeverReturns() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60),
                 .drive(seconds: 600, kmh: 60, adapter: .disconnected),
                 .park(seconds: 400, adapter: .disconnected)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finished.first?.reason, .adapterSilent)
        XCTAssertEqual(sim.finishedKm, 15, accuracy: 0.3)
    }

    func testRelaunchCountsDistanceDrivenWhileAppWasDead() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 120, kmh: 60), .appKilled(seconds: 60, kmh: 60),
                 .drive(seconds: 120, kmh: 60), .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finishedKm, 5, accuracy: 0.3)
    }

    func testWalkingAwayAfterEngineOffIsNotCounted() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60), .park(seconds: 10),
                 .drive(seconds: 400, kmh: 5, adapter: .disconnected)])
        XCTAssertEqual(sim.finished.count, 1)
        XCTAssertEqual(sim.finishedKm, 5, accuracy: 0.05)
    }

    func testNoDoubleCountingWhenAdapterAndGpsBothWork() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 900, kmh: 80), .park(seconds: 200)])
        XCTAssertEqual(sim.finishedKm, 20, accuracy: 0.1)
    }
}

// MARK: - B5: списание топлива из бака

final class B5FuelLedgerTests: XCTestCase {
    func testFuelIsDeductedOnceAcrossRelaunch() {
        var sim = TripSimulator()
        sim.run([.drive(seconds: 300, kmh: 60), .appKilled(seconds: 20, kmh: 60),
                 .drive(seconds: 300, kmh: 60), .park(seconds: 200)])
        XCTAssertEqual(sim.finished.count, 1)
        let burned = sim.finished[0].draft.fuelLiters
        XCTAssertGreaterThan(burned, 0.3)
        // Допуск 0,02 л: списанное между последним сохранением черновика (раз в 30 с) и выгрузкой приложения
        // в черновик не попадает — это не больше полуминуты расхода.
        XCTAssertEqual(sim.fuelTaken, burned, accuracy: 0.02, "каждый литр списан ровно один раз")
    }

    func testLongBackgroundStretchIsNotLost() {
        var engine = TripEngine()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        // Два часа без обновления экрана: списание накопилось больше чем на 2 литра.
        for second in 0...7200 {
            _ = engine.obd(OBDReading(rpm: 2500, speed: 90, maf: 9), at: start.addingTimeInterval(Double(second)))
        }
        let liters = engine.draft?.fuelLiters ?? 0
        XCTAssertGreaterThan(liters, 2)
        XCTAssertEqual(engine.takeBurnedFuel(correction: 1), liters, accuracy: 0.001)
        XCTAssertEqual(engine.takeBurnedFuel(correction: 1), 0)
    }
}

// MARK: - B6: выгрузка CSV

final class B6ExportTests: XCTestCase {
    private func row(note: String = "") -> TripCSV.Row {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        return TripCSV.Row(start: start, end: start.addingTimeInterval(1800), from: "Дом", to: "Работа",
                           km: 21.5, kmObd: 21.5, kmGps: 21.2, durationMinutes: 30, avgKmh: 43, maxKmh: 92,
                           fuelLiters: 1.7, litersPer100: 7.9, odoStartKm: nil, odoEndKm: nil, note: note)
    }

    func testFileStartsWithBOMForExcel() {
        let data = TripCSV.data([row()])
        XCTAssertEqual(Array(data.prefix(3)), [0xEF, 0xBB, 0xBF])
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("Работа"))
    }

    func testEveryExportHasItsOwnFileName() {
        let first = TripCSV.fileName(at: Date(timeIntervalSince1970: 1_800_000_000))
        let second = TripCSV.fileName(at: Date(timeIntervalSince1970: 1_800_000_065))
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasSuffix(".csv"))
        XCTAssertTrue(first.hasPrefix("pulse-drive-trips-"))
    }

    func testLinesEndWithCRLF() {
        let text = String(decoding: TripCSV.data([row(), row()]), as: UTF8.self)
        XCTAssertEqual(text.components(separatedBy: "\r\n").count, 3)
    }

    func testFormulaInNoteIsNotExecuted() {
        let text = String(decoding: TripCSV.data([row(note: "=HYPERLINK(\"x\")")]), as: UTF8.self)
        XCTAssertTrue(text.contains("\"'=HYPERLINK(\"\"x\"\")\""))
    }
}
