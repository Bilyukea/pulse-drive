import Foundation
import XCTest
@testable import PulseCore

/// Голосовая команда маршрута, остаток топлива, ограничения скорости (синтетические координаты около 0°, 0°).
final class DriveFeaturesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: «Построй маршрут на …»

    func testRouteTriggerExtractsDestination() {
        XCTAssertEqual(RouteTrigger.destination(in: "Построй маршрут на Прондницкую 74"), "Прондницкую 74")
        XCTAssertEqual(RouteTrigger.destination(in: "построить маршрут до Biedronka"), "Biedronka")
        XCTAssertEqual(RouteTrigger.destination(in: "Проложи маршрут в Вавель."), "Вавель")
        XCTAssertEqual(RouteTrigger.destination(in: "маршрут домой"), "домой")
        XCTAssertEqual(RouteTrigger.destination(in: "ну давай построй маршрут к работе"), "работе")
        XCTAssertEqual(RouteTrigger.destination(in: "Построй маршрутом на дачу"), "дачу")
        XCTAssertNil(RouteTrigger.destination(in: "построй маршрут на"))
        XCTAssertTrue(RouteTrigger.isCommand("построй маршрут на"))
        // Обычный разговор — не команда.
        XCTAssertNil(RouteTrigger.destination(in: "какой длинный маршрут сегодня был"))
        XCTAssertFalse(RouteTrigger.isCommand("поедем завтра на море"))
    }

    // MARK: Топливо

    private func trip(hours: Double, km: Double, liters: Double?) -> FuelMath.TripFuel {
        FuelMath.TripFuel(start: t0.addingTimeInterval(hours * 3600), km: km, rawLiters: liters)
    }

    func testRemainingAfterFullTank() {
        let fills = [FuelFill(date: t0, liters: nil, full: true)]
        let trips = [trip(hours: -5, km: 30, liters: 3),          // до заправки — не считается
                     trip(hours: 1, km: 50, liters: 4),
                     trip(hours: 3, km: 20, liters: nil)]         // без адаптера
        let left = FuelMath.remaining(capacity: 50, fills: fills, trips: trips, factor: 1.1, current: 0.5)
        XCTAssertEqual(left?.liters ?? 0, 50 - 4.4 - 0.5, accuracy: 0.0001)
        XCTAssertEqual(left?.unknownKm, 20)
        XCTAssertNil(FuelMath.remaining(capacity: 50, fills: [], trips: trips, factor: 1))
        // Долив после поездки прибавляется, но не больше объёма бака.
        let drive = [trip(hours: 1, km: 50, liters: 4)]
        let topped = fills + [FuelFill(date: t0.addingTimeInterval(2 * 3600), liters: 10, full: false)]
        XCTAssertEqual(FuelMath.remaining(capacity: 50, fills: topped, trips: drive, factor: 1)?.liters ?? 0, 50, accuracy: 0.0001)
        let little = fills + [FuelFill(date: t0.addingTimeInterval(2 * 3600), liters: 3, full: false)]
        XCTAssertEqual(FuelMath.remaining(capacity: 50, fills: little, trips: drive, factor: 1)?.liters ?? 0, 49, accuracy: 0.0001)
    }

    func testRangeUsesRecentConsumption() {
        let trips = (0..<10).map { trip(hours: Double($0), km: 50, liters: 4) }   // 8 л/100 км
        XCTAssertEqual(FuelMath.range(liters: 40, trips: trips, factor: 1) ?? 0, 500, accuracy: 0.001)
        XCTAssertNil(FuelMath.range(liters: 40, trips: [trip(hours: 0, km: 5, liters: 0.4)], factor: 1))
    }

    func testCalibrationBetweenTwoFullTanks() {
        let fills = [FuelFill(date: t0, liters: nil, full: true),
                     FuelFill(date: t0.addingTimeInterval(48 * 3600), liters: 5, full: false),
                     FuelFill(date: t0.addingTimeInterval(96 * 3600), liters: 31, full: true)]
        let trips = (0..<8).map { trip(hours: Double($0) * 10 + 1, km: 50, liters: 4) }   // 400 км, 32 л оценки
        let calibration = FuelMath.calibration(fills: fills, trips: trips)
        XCTAssertEqual(calibration?.poured, 36)
        XCTAssertEqual(calibration?.estimated, 32)
        XCTAssertEqual(calibration?.factor ?? 0, 1.125, accuracy: 0.0001)
        // Больше 10 % пути без оценки расхода — поправку не считаем.
        let gaps = trips + [trip(hours: 50, km: 60, liters: nil)]
        XCTAssertNil(FuelMath.calibration(fills: fills, trips: gaps))
    }

    // MARK: Ограничения скорости

    func testParseLimits() {
        XCTAssertEqual(SpeedLimits.parse("50"), 50)
        XCTAssertEqual(SpeedLimits.parse("30 mph"), 48)
        XCTAssertEqual(SpeedLimits.parse("PL:rural"), 90)
        XCTAssertNil(SpeedLimits.parse("none"))
        XCTAssertNil(SpeedLimits.parse("walk"))
        XCTAssertEqual(SpeedLimits.limit(tags: ["highway": "primary", "maxspeed": "70"])?.limit, 70)
        XCTAssertEqual(SpeedLimits.limit(tags: ["highway": "primary", "maxspeed": "70"])?.implicit, false)
        XCTAssertEqual(SpeedLimits.limit(tags: ["highway": "residential", "maxspeed:type": "PL:urban"])?.limit, 50)
        XCTAssertEqual(SpeedLimits.limit(tags: ["highway": "residential", "maxspeed:type": "PL:urban"])?.implicit, true)
        XCTAssertEqual(SpeedLimits.limit(tags: ["highway": "motorway"])?.limit, 140)
        XCTAssertNil(SpeedLimits.limit(tags: ["highway": "secondary"]), "без тега и без однозначного правила — неизвестно")
    }

    /// Дорога на восток по экватору с ограничением 50; машина едет по ней 70, потом 52, потом сворачивает
    /// на север, где ограничения нет.
    func testAnalyzeTrack() {
        let road = LimitedRoad(highway: "primary", limit: 50, implicit: false,
                               nodes: [(0.0001, 0.0), (0.0001, 0.02)])
        let north = LimitedRoad(highway: "secondary", limit: nil, implicit: false,
                                nodes: [(0.0, 0.02), (0.02, 0.02)])
        // ~111 м на 0,001° долготы; шаг 10 с.
        var track: [TripPoint] = []
        for i in 0...10 { track.append(TripPoint(t: Double(i) * 10, lat: 0, lon: Double(i) * 0.001, kmh: i < 5 ? 70 : 52)) }
        for i in 1...3 { track.append(TripPoint(t: 100 + Double(i) * 10, lat: Double(i) * 0.002, lon: 0.0201, kmh: 60)) }
        let stats = SpeedLimits.analyze(track: track, roads: [road, north])
        XCTAssertEqual(stats.knownKm, 1.112, accuracy: 0.005)
        // 70 при 50 — четыре отрезка, на стыке (61 км/ч) — пятый; 52 — в пределах погрешности.
        XCTAssertEqual(stats.overKm, 0.556, accuracy: 0.005)
        XCTAssertEqual(stats.over10Km, stats.overKm, accuracy: 0.0001)
        XCTAssertEqual(stats.over20Km, 0, accuracy: 0.0001)
        XCTAssertEqual(stats.maxExcess, 20, accuracy: 0.0001)
        XCTAssertEqual(stats.maxLimit, 50)
        XCTAssertEqual(stats.unknownKm, 1.59, accuracy: 0.01)
        XCTAssertEqual(stats.overSeconds, 50)
        XCTAssertEqual(stats.overShare, 0.5, accuracy: 0.01)
    }

    func testOppositeDirectionRoadIsIgnored() {
        // Дорога поперёк движения рядом — не та, по которой едем.
        let crossing = LimitedRoad(highway: "residential", limit: 30, implicit: false,
                                   nodes: [(-0.001, 0.0005), (0.001, 0.0005)])
        let track = [TripPoint(t: 0, lat: 0, lon: 0, kmh: 60), TripPoint(t: 10, lat: 0, lon: 0.001, kmh: 60)]
        let stats = SpeedLimits.analyze(track: track, roads: [crossing])
        XCTAssertEqual(stats.knownKm, 0)
        XCTAssertGreaterThan(stats.unknownKm, 0)
    }

    func testOverpassQueryAndParse() throws {
        let track = (0..<500).map { TripPoint(t: Double($0), lat: 0, lon: Double($0) * 0.0001) }
        let query = try XCTUnwrap(SpeedLimits.overpassQuery(track: track))
        XCTAssertTrue(query.hasPrefix("[out:json]"))
        XCTAssertTrue(query.contains("way(around:30,0.00000,0.00000,"))
        XCTAssertTrue(query.contains("0.00000,0.04990)"), "последняя точка трека всегда в запросе")
        let response: [String: Any] = ["elements": [
            ["type": "way", "tags": ["highway": "primary", "maxspeed": "60"],
             "geometry": [["lat": 0.0, "lon": 0.0], ["lat": 0.0, "lon": 0.01]]],
            ["type": "way", "tags": ["highway": "tertiary"], "geometry": [["lat": 0.0, "lon": 0.0]]],
        ]]
        let roads = SpeedLimits.roads(fromOverpass: try JSONSerialization.data(withJSONObject: response))
        XCTAssertEqual(roads.count, 1)
        XCTAssertEqual(roads.first?.limit, 60)
    }

    func testStatsAddKeepsWorst() {
        var total = SpeedLimits.Stats(knownKm: 10, overKm: 1, maxExcess: 12, maxLimit: 50, maxAtSecond: 30)
        total.add(SpeedLimits.Stats(knownKm: 5, overKm: 2, maxExcess: 25, maxLimit: 90, maxAtSecond: 100))
        XCTAssertEqual(total.knownKm, 15)
        XCTAssertEqual(total.overKm, 3)
        XCTAssertEqual(total.maxExcess, 25)
        XCTAssertEqual(total.maxLimit, 90)
    }
}

final class YesNoTests: XCTestCase {
    func testAnswers() {
        XCTAssertEqual(YesNo.parse("Да"), true)
        XCTAssertEqual(YesNo.parse("да, сохрани"), true)
        XCTAssertEqual(YesNo.parse("Сохранить"), true)
        XCTAssertEqual(YesNo.parse("нет"), false)
        XCTAssertEqual(YesNo.parse("не надо"), false)
        XCTAssertEqual(YesNo.parse("Не сохраняй"), false)
        XCTAssertNil(YesNo.parse("какая погода"))
        XCTAssertNil(YesNo.parse("дача"), "«да» только отдельным словом")
    }
}
