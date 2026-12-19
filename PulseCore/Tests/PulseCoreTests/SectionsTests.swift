import Foundation
import XCTest
@testable import PulseCore

/// Этап D: квоты маршрутов, парковка, поиск без диакритики, качество покрытия, стоимость, диагностика.
final class SectionsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testRouteQuotaSeparatesCounterAndSDKCalls() {
        var log = RouteQuotaLog()
        log.add(RouteCall(at: now, reason: .start, session: "a", result: "pending", counted: true, countAfter: 22))
        log.finish(session: "a", result: "ok")
        log.add(RouteCall(at: now, reason: .addStop, session: "a", result: "pending", counted: true, countAfter: 23))
        log.finish(session: "a", result: "networkError")
        log.add(RouteCall(at: now, reason: .start, session: "b", result: "limit", counted: false, countAfter: 30))
        let day = log.day(now)
        XCTAssertEqual(day, RouteQuotaLog.Day(sdkCalls: 2, succeeded: 1, counted: 2, refused: 1, sessions: 2))
        XCTAssertEqual(log.calls.first?.result, "ok")
    }

    func testRouteQuotaKeepsLastEntries() {
        var log = RouteQuotaLog()
        for index in 0..<(RouteQuotaLog.keep + 20) {
            log.add(RouteCall(at: now, reason: .start, session: "\(index)", result: "ok", counted: true, countAfter: index))
        }
        XCTAssertEqual(log.calls.count, RouteQuotaLog.keep)
        XCTAssertEqual(log.calls.first?.session, "20")
    }

    func testRepeatedGoToSamePlaceIsNotNewRoute() {
        XCTAssertTrue(RouteQuotaLog.isSameDestination((50.06, 19.94), (50.0601, 19.9401)))
        XCTAssertFalse(RouteQuotaLog.isSameDestination((50.06, 19.94), (50.07, 19.94)))
    }

    func testLateAutomaticParkingDoesNotReplaceFreshManual() {
        let tripEnd = now
        XCTAssertTrue(ParkingRules.shouldSaveAutomatic(at: tripEnd, latest: nil))
        XCTAssertTrue(ParkingRules.shouldSaveAutomatic(at: tripEnd, latest: (now.addingTimeInterval(-86_400), false)))
        XCTAssertFalse(ParkingRules.shouldSaveAutomatic(at: tripEnd, latest: (now.addingTimeInterval(60), false)),
                       "ручная парковка после остановки свежее")
        XCTAssertFalse(ParkingRules.shouldSaveAutomatic(at: tripEnd, latest: (now.addingTimeInterval(-300), false)))
        XCTAssertTrue(ParkingRules.shouldSaveAutomatic(at: tripEnd, latest: (now.addingTimeInterval(60), true)))
    }

    func testParkingReminderDate() {
        XCTAssertEqual(ParkingRules.reminderDate(paidUntil: now.addingTimeInterval(3600), now: now), now.addingTimeInterval(3000))
        XCTAssertEqual(ParkingRules.reminderDate(paidUntil: now.addingTimeInterval(300), now: now), now.addingTimeInterval(5),
                       "до конца оплаты меньше 10 минут — напомнить сразу")
        XCTAssertNil(ParkingRules.reminderDate(paidUntil: now.addingTimeInterval(-60), now: now))
        XCTAssertNil(ParkingRules.reminderDate(paidUntil: nil, now: now))
    }

    func testSearchWithoutDiacritics() {
        XCTAssertTrue(TextFold.matches("Łódź Kaliska", query: "lodz"))
        XCTAssertTrue(TextFold.matches("ul. Świętokrzyska 12", query: "swietokrzyska"))
        XCTAssertTrue(TextFold.matches("Żabka", query: "ZABKA"))
        XCTAssertTrue(TextFold.matches("Ёлки-палки", query: "елки"))
        XCTAssertTrue(TextFold.matches("Kraków", query: "Kraków"))
        XCTAssertFalse(TextFold.matches("Gdańsk", query: "gdynia"))
    }

    func testCoverage() throws {
        let segments = [TripSegment(source: .obd, start: 0, end: 600, km: 15, fuelLiters: 1),
                        TripSegment(source: .gps, start: 600, end: 900, km: 5, fuelLiters: nil)]
        let coverage = try XCTUnwrap(TripQuality.coverage(segments))
        XCTAssertEqual(coverage.obd, 0.75, accuracy: 1e-9)
        XCTAssertEqual(coverage.gps, 0.25, accuracy: 1e-9)
        XCTAssertEqual(coverage.fuel, 0.75, accuracy: 1e-9)
        XCTAssertNil(TripQuality.coverage([]))
    }

    func testCostUsesPriceAtTripTime() throws {
        let atTrip = try XCTUnwrap(TripQuality.cost(fuelLiters: 2, factor: 1.1, priceAtTrip: 6, currentPrice: 7))
        XCTAssertEqual(atTrip.value, 13.2, accuracy: 1e-9)
        XCTAssertFalse(atTrip.byCurrentPrice)
        let estimate = try XCTUnwrap(TripQuality.cost(fuelLiters: 2, factor: 1, priceAtTrip: nil, currentPrice: 7))
        XCTAssertTrue(estimate.byCurrentPrice, "у старой поездки без цены — оценка, помечается")
        XCTAssertNil(TripQuality.cost(fuelLiters: nil, factor: 1, priceAtTrip: 6, currentPrice: 7))
        XCTAssertNil(TripQuality.cost(fuelLiters: 2, factor: 1, priceAtTrip: nil, currentPrice: 0))
    }

    func testDiagnosticsReportIsAnonymous() throws {
        let log = ["> 0902", "< 49 02 01 JTDBR23E901234567", "GPS 50.061947, 19.936856 ok",
                   "device 1A2B3C4D-1111-2222-3333-444455556666", "mac 00:1A:7D:DA:71:13", "key AIzaSyA-abcdefghijk123",
                   "ATI → ELM327 v2.2", "IOS-Vlink"]
        let data = try DiagnosticsReport.make(appVersion: "0.4.0 (1)", adapterID: "IOS-Vlink", protocolName: "ISO 15765-4",
                                              declared: [0x0C, 0x0D, 0x05],
                                              lines: [.init(pid: "0C", name: "Обороты", declared: true, read: true,
                                                            value: 800, unit: "об/мин", ageSeconds: 1)],
                                              log: log)
        let text = String(decoding: data, as: UTF8.self)
        for secret in ["JTDBR23E901234567", "50.061947", "1A2B3C4D-1111", "00:1A:7D", "AIzaSyA"] {
            XCTAssertFalse(text.contains(secret), secret)
        }
        XCTAssertTrue(text.contains("ELM327 v2.2"))
        XCTAssertTrue(text.contains("IOS-Vlink"))
        XCTAssertTrue(text.contains("\"0C\""))
        XCTAssertTrue(text.contains("\"05\""))
    }
}
