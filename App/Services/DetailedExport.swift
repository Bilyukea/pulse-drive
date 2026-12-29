import Foundation

/// Подробная выгрузка поездок для разбора (JSON): треки с координатами, посекундные отсчёты, участки,
/// превышения, замеры аккумулятора и заправки. Файл уходит только туда, куда владелец отправит его сам.
enum DetailedExport {
    struct File: Encodable {
        var app: String
        var version: String
        var exported: Date
        /// Поправка расхода (литры с поправкой = литры по оценке × поправка).
        var fuelCorrection: Double
        var trips: [Trip]
        var battery: [BatteryEvent]
        var fuelFills: [FuelFill]
        var tankCapacityLiters: Double
    }

    struct Trip: Encodable {
        var uid: String
        var start: Date
        var end: Date
        var startPlace: String
        var endPlace: String
        var note: String
        var distanceKm: Double
        var distanceObdKm: Double
        var distanceGpsKm: Double
        var gpsOnly: Bool
        /// Расход по оценке без поправки и с поправкой, л.
        var fuelLitersEstimated: Double?
        var fuelLiters: Double?
        var fuelPricePerLiter: Double?
        var maxSpeedKmh: Double
        var coolantC: Double?
        var odometerStartKm: Double?
        var odometerEndKm: Double?
        var fuelLevelStart: Double?
        var fuelLevelEnd: Double?
        /// Трек: секунды от начала, широта, долгота, скорость.
        var track: [TripPoint]
        /// Посекундные отсчёты: скорость, обороты, мгновенный расход л/ч, высота.
        var samples: [TripSample]
        /// Участки: откуда расстояние (адаптер или GPS), где измерялся расход.
        var segments: [TripSegment]
        /// Поездка без записи: маршрут, время и расход — оценка.
        var virtual: Bool
        var speeding: SpeedLimits.Stats?
        var googleSpeeding: [SpeedingStore.GoogleMark]
    }

    static func make(_ trips: [CarTrip], correction: Double, now: Date = Date()) -> URL? {
        let speeding = SpeedingStore.shared
        let file = File(
            app: AppVariant.isLab ? "Pulse Drive Lab" : "Pulse Drive",
            version: AppVariant.version,
            exported: now,
            fuelCorrection: correction,
            trips: trips.sorted { $0.start < $1.start }.map { trip in
                Trip(uid: trip.uid, start: trip.start, end: trip.end, startPlace: trip.startPlace, endPlace: trip.endPlace,
                     note: trip.note, distanceKm: trip.distanceKm, distanceObdKm: trip.distanceObdKm,
                     distanceGpsKm: trip.distanceGpsKm, gpsOnly: trip.gpsOnly, fuelLitersEstimated: trip.fuelLiters,
                     fuelLiters: trip.fuelLiters.map { $0 * correction }, fuelPricePerLiter: trip.fuelPrice,
                     maxSpeedKmh: trip.maxSpeed, coolantC: trip.coolantC, odometerStartKm: trip.odoStartKm,
                     odometerEndKm: trip.odoEndKm, fuelLevelStart: trip.fuelLevelStart, fuelLevelEnd: trip.fuelLevelEnd,
                     track: trip.track, samples: trip.samples, segments: trip.segments,
                     virtual: trip.isVirtual,
                     speeding: speeding.results[trip.uid],
                     googleSpeeding: speeding.googleMarks(from: trip.start, to: trip.end))
            },
            battery: BatteryStore.shared.events,
            fuelFills: FuelStore.shared.fills,
            tankCapacityLiters: FuelStore.capacity)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(file) else { return nil }
        let stamp = now.formatted(.iso8601.year().month().day().dateSeparator(.dash))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-drive-poezdki-\(stamp).json")
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
    }
}
