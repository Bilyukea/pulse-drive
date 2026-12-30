import Foundation
import XCTest
@testable import PulseCore

/// Выгрузка треков: прореживание под лимиты Google Earth, KML, сводная таблица (координаты около 0°, 0°).
final class TrackExportTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)   // 15 января 2027, 08:00 UTC

    private var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    /// Прямая на восток с лёгким шумом ±1 м и одним поворотом на север.
    private func line(count: Int) -> [TripPoint] {
        (0..<count).map { i in
            let noise = (i % 2 == 0 ? 1.0 : -1.0) / 110_540
            return i < count / 2
                ? TripPoint(t: Double(i), lat: noise, lon: Double(i) * 0.0001, kmh: 50)
                : TripPoint(t: Double(i), lat: Double(i - count / 2) * 0.0001, lon: Double(count / 2) * 0.0001, kmh: 50)
        }
    }

    func testSimplifyKeepsShape() {
        let points = line(count: 200)
        let thin = TrackExport.simplify(points, tolerance: 2)
        XCTAssertLessThanOrEqual(thin.count, 4, "две прямые — концы и поворот")
        XCTAssertEqual(thin.first, points.first)
        XCTAssertEqual(thin.last, points.last)
        XCTAssertTrue(thin.contains(points[100]) || thin.contains(points[99]), "поворот сохранён")
        XCTAssertGreaterThan(TrackExport.simplify(points, tolerance: 0.1).count, 100, "шум больше допуска — зигзаг остаётся")
    }

    func testFitStaysWithinBudget() {
        // Зигзаг, который нельзя упростить при малом допуске.
        let zigzag = (0..<5_000).map { i in
            TripPoint(t: Double(i), lat: (i % 2 == 0 ? 0 : 0.0002), lon: Double(i) * 0.00005)
        }
        let fitted = TrackExport.fit([zigzag, zigzag], budget: 1_000)
        XCTAssertLessThanOrEqual(fitted.tracks.map(\.count).reduce(0, +), 1_000)
        XCTAssertGreaterThan(fitted.tolerance, 2)
        XCTAssertEqual(TrackExport.fit([line(count: 50)]).tolerance, 2)
    }

    private func trip(_ uid: String, hours: Double, virtual: Bool = false) -> TrackExport.Trip {
        TrackExport.Trip(uid: uid, start: t0.addingTimeInterval(hours * 3600),
                         end: t0.addingTimeInterval(hours * 3600 + 1200), startPlace: "Дом & сад", endPlace: "Работа",
                         km: 12.34, liters: virtual ? nil : 1.06, virtual: virtual, track: line(count: 20),
                         samples: [TripSample(t: 0, kmh: 48, rpm: 1500, lph: 2.5, alt: 210),
                                   TripSample(t: 10, kmh: 52, rpm: 1800, lph: 3.1, alt: 212)])
    }

    func testKML() {
        let kml = TrackExport.kml([trip("b", hours: 26), trip("a", hours: 0), trip("c", hours: 27, virtual: true)],
                                  title: "Pulse Drive <тест>", calendar: utc)
        XCTAssertTrue(kml.hasPrefix("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<kml xmlns=\"http://www.opengis.net/kml/2.2\">"))
        XCTAssertTrue(kml.contains("<name>Pulse Drive &lt;тест&gt;</name>"))
        XCTAssertEqual(kml.components(separatedBy: "<Placemark>").count - 1, 3)
        XCTAssertEqual(kml.components(separatedBy: "<Folder>").count - 1, 2, "папка на каждый день")
        XCTAssertEqual(kml.components(separatedBy: "</Folder>").count - 1, 2)
        XCTAssertTrue(kml.contains("<name>08:00–08:20 · 12,3 км</name>"))
        XCTAssertTrue(kml.contains("Дом &amp; сад → Работа. Топливо ≈ 1,1 л"))
        XCTAssertTrue(kml.contains("· без записи</name>"))
        XCTAssertTrue(kml.contains("<styleUrl>#virtual</styleUrl>"))
        XCTAssertTrue(kml.contains("<coordinates>0.000000,0.000009 "), "долгота, широта")
        XCTAssertTrue(kml.hasSuffix("</Document>\n</kml>\n"))
        XCTAssertLessThan(kml.range(of: "15 января")!.lowerBound, kml.range(of: "16 января")!.lowerBound, "по времени")
    }

    func testPointsCSV() {
        let csv = TrackExport.pointsCSV([trip("a", hours: 0)])
        let lines = csv.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, TrackExport.csvHeader)
        XCTAssertEqual(lines.count, 21)
        XCTAssertEqual(lines[1], "a,2027-01-15T08:00:00Z,0.000009,0.000000,50.0,1500,2.50,210,0")
        XCTAssertTrue(lines[11].hasSuffix(",1800,3.10,212,0"), "отсчёт на 10-й секунде")
        XCTAssertTrue(lines[5].hasSuffix(",50.0,,,,0"), "отсчёта ближе 2 секунд нет — пусто")
    }
}
