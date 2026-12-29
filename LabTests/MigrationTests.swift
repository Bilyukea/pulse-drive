import Foundation
import SwiftData
import XCTest

/// Схема базы версии 1.7 (рабочая Pulse Drive до Lab 0.2) — копии моделей поездки и парковки без полей,
/// добавленных позже. Места с тех пор не менялись.
enum Schema17 {
    @Model
    final class ParkingSpot {
        var uid: String = UUID().uuidString
        var date: Date = Date()
        var lat: Double = 0
        var lon: Double = 0
        var address: String = ""
        var note: String = ""
        var automatic: Bool = false

        init(lat: Double, lon: Double, automatic: Bool, date: Date = Date()) {
            self.lat = lat
            self.lon = lon
            self.automatic = automatic
            self.date = date
        }
    }

    @Model
    final class CarTrip {
        var uid: String = UUID().uuidString
        var start: Date = Date()
        var end: Date = Date()
        var distanceObdKm: Double = 0
        var distanceGpsKm: Double = 0
        var distanceManualKm: Double?
        var fuelLiters: Double?
        var maxSpeed: Double = 0
        var odoStartKm: Double?
        var odoEndKm: Double?
        var coolantC: Double?
        var fuelLevelStart: Double?
        var fuelLevelEnd: Double?
        var startPlace: String = ""
        var endPlace: String = ""
        var note: String = ""
        var trackData: Data = Data()
        var speedData: Data = Data()
        var samplesData: Data = Data()
        var gpsOnly: Bool = false

        init(start: Date, end: Date) {
            self.start = start
            self.end = end
        }
    }
}

/// Проверка совместимости: база, созданная схемой 1.7, открывается новой схемой без потери поездок.
@MainActor
final class MigrationTests: XCTestCase {
    func testStoreFrom17OpensWithNewSchema() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("lab-migration-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("old.store")
        let base = Date(timeIntervalSince1970: 1_790_000_000)

        // 1. Искусственная база версии 1.7: две поездки (адаптер и только GPS), место и парковка.
        do {
            let oldSchema = Schema([Schema17.CarTrip.self, SavedPlace.self, Schema17.ParkingSpot.self])
            let configuration = ModelConfiguration(schema: oldSchema, url: url, cloudKitDatabase: .none)
            let container = try ModelContainer(for: oldSchema, configurations: [configuration])
            let context = container.mainContext
            let obd = Schema17.CarTrip(start: base, end: base.addingTimeInterval(1800))
            obd.uid = "trip-obd"
            obd.distanceObdKm = 21.4
            obd.distanceGpsKm = 21.1
            obd.fuelLiters = 1.6
            obd.note = "заметка"
            obd.startPlace = "Дом"
            let gps = Schema17.CarTrip(start: base.addingTimeInterval(7200), end: base.addingTimeInterval(8000))
            gps.uid = "trip-gps"
            gps.distanceGpsKm = 7.5
            gps.gpsOnly = true
            context.insert(obd)
            context.insert(gps)
            context.insert(SavedPlace(name: "Работа", address: "—", lat: 0, lon: 0, category: "work"))
            let spot = Schema17.ParkingSpot(lat: 0, lon: 0, automatic: false, date: base)
            spot.note = "этаж -2"
            context.insert(spot)
            try context.save()
        }

        // 2. Та же база новой схемой (как после обновления приложения).
        let configuration = ModelConfiguration(schema: Store.schema, url: url, cloudKitDatabase: .none)
        let container = try ModelContainer(for: Store.schema, configurations: [configuration])
        let context = container.mainContext
        let trips = try context.fetch(FetchDescriptor<CarTrip>(sortBy: [SortDescriptor(\.start)]))
        XCTAssertEqual(trips.count, 2)
        XCTAssertEqual(try context.fetchCount(FetchDescriptor<SavedPlace>()), 1)
        let spots = try context.fetch(FetchDescriptor<ParkingSpot>())
        XCTAssertEqual(spots.count, 1)
        XCTAssertEqual(spots.first?.note, "этаж -2", "ручная заметка сохранилась")
        XCTAssertEqual(spots.first?.floor, "")
        XCTAssertNil(spots.first?.paidUntil)
        XCTAssertNil(spots.first?.photo)

        let obd = trips[0], gps = trips[1]
        XCTAssertEqual(obd.uid, "trip-obd")
        XCTAssertTrue(obd.segments.isEmpty, "старая поездка — без участков")
        XCTAssertNil(obd.fuelPrice, "цены на момент старой поездки нет")
        XCTAssertEqual(obd.distanceKm, 21.4, accuracy: 1e-9, "пробег старой поездки не изменился")
        XCTAssertEqual(obd.fuelPer100(factor: 1) ?? 0, 1.6 / 21.4 * 100, accuracy: 1e-9)
        XCTAssertEqual(obd.note, "заметка")
        XCTAssertEqual(obd.startPlace, "Дом")
        XCTAssertFalse(obd.isVirtual, "старые поездки — записанные, не «без записи»")
        XCTAssertEqual(gps.distanceKm, 7.5, accuracy: 1e-9)

        // 3. Склейка старых поездок разного типа — по новым правилам (B3).
        obd.fill(from: obd.record.merged(with: gps.record))
        context.delete(gps)
        try context.save()
        let merged = try XCTUnwrap(try context.fetch(FetchDescriptor<CarTrip>()).first)
        XCTAssertEqual(merged.distanceKm, 28.9, accuracy: 1e-9)
        XCTAssertEqual(merged.segments.count, 2)
        XCTAssertEqual(merged.fuelPer100(factor: 1) ?? 0, 1.6 / 21.4 * 100, accuracy: 1e-9)
    }
}
