import Foundation
import XCTest
@testable import PulseCore

/// Поведение, перенесённое в PulseCore без изменений: разбор ответов адаптера, фильтр трека, черновик поездки.
/// Координаты в тестах искусственные (сетка вокруг нулевой точки), реальных поездок здесь нет.
final class BaselineTests: XCTestCase {
    func testOBDParsing() {
        XCTAssertEqual(OBDMath.speed("41 0D 3C\r\r>"), 60)
        XCTAssertEqual(OBDMath.rpm("41 0C 1A F8"), 1726)
        XCTAssertEqual(OBDMath.maf("41 10 01 F4"), 5)
        XCTAssertEqual(OBDMath.coolant("41 05 7B"), 83)
        XCTAssertEqual(OBDMath.voltage("14.1V"), 14.1)
        XCTAssertNil(OBDMath.speed("NO DATA"))
        XCTAssertNil(OBDMath.speed("SEARCHING...\r\nUNABLE TO CONNECT"))
        XCTAssertEqual(OBDMath.supported("41 00 BE 1F A8 13", base: 0).contains(0x0D), true)
        XCTAssertEqual(OBDMath.odometerUDS("62 01 03 01 01 E2 40"), 123_456)
    }

    func testHaversine() {
        // Один градус широты — около 111,2 км.
        XCTAssertEqual(OBDMath.haversineKm(lat1: 0, lon1: 0, lat2: 1, lon2: 0), 111.2, accuracy: 0.1)
    }

    func testThinKeepsEnds() {
        let items = Array(0..<10_000)
        let thinned = Series.thin(items, limit: 100)
        XCTAssertEqual(thinned.count, 100)
        XCTAssertEqual(thinned.first, 0)
        XCTAssertEqual(thinned.last, 9_999)
        XCTAssertEqual(Series.thin([1, 2, 3], limit: 100), [1, 2, 3])
    }

    func testFilterHoldsPositionWhileStanding() {
        var filter = TrackFilter()
        var points: [TripPoint] = []
        // Стоим минуту, позиция «гуляет» на ±15 м.
        for second in 0..<60 {
            let jitter = Double(second % 5 - 2) * 0.00005
            if let point = filter.add(t: Double(second), lat: jitter, lon: -jitter, accuracy: 10,
                                      gpsSpeed: 0, obdSpeed: 0) {
                points.append(point)
            }
        }
        XCTAssertLessThanOrEqual(points.count, 2, "на стоянке трек не растёт")
    }

    func testDraftIntegratesObdSpeed() {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var draft = TripDraft(start: start, lastAlive: start)
        // 10 минут ровно 60 км/ч — 10 км.
        for second in 0...600 {
            draft.addSample(speed: 60, maf: 5, rpm: 2000, at: start.addingTimeInterval(Double(second)))
        }
        XCTAssertEqual(draft.distanceKm, 10, accuracy: 0.01)
        XCTAssertTrue(draft.hasFuel)
        XCTAssertEqual(draft.maxSpeed, 60)
        XCTAssertEqual(draft.samples.count, 601)
    }

    func testDraftRoundTrip() throws {
        let start = Date(timeIntervalSince1970: 1_000_000)
        var draft = TripDraft(start: start, lastAlive: start)
        draft.addSample(speed: 30, maf: nil, rpm: 900, at: start)
        draft.addLocation(lat: 0, lon: 0, accuracy: 5, gpsSpeed: 8, altitude: 100, at: start.addingTimeInterval(1))
        let data = try JSONEncoder().encode(draft)
        let back = try JSONDecoder().decode(TripDraft.self, from: data)
        XCTAssertEqual(back.start, draft.start)
        XCTAssertEqual(back.track, draft.track)
        XCTAssertEqual(back.samples, draft.samples)
    }
}
