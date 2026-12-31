import Foundation
import SwiftData

/// Импорт поездок из файла выгрузки («Для разбора (JSON)») с другого телефона.
enum TripImporter {
    struct Summary: Identifiable {
        let id = UUID()
        var added = 0
        var replaced = 0
        var skipped = 0
        var fills = 0
        var problem: String?

        var text: String {
            if let problem { return problem }
            var parts = ["Добавлено поездок: \(added)"]
            if replaced > 0 { parts.append("вместо поездок без записи: \(replaced)") }
            if skipped > 0 { parts.append("уже были: \(skipped)") }
            if fills > 0 { parts.append("заправок: \(fills)") }
            return parts.joined(separator: ", ") + "."
        }
    }

    @MainActor
    static func run(_ url: URL) -> Summary {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: url), let file = try? decoder.decode(DetailedExport.File.self, from: data) else {
            return Summary(problem: "Это не файл выгрузки Pulse Drive (нужен «Для разбора (JSON)»).")
        }
        let context = MainStore.shared.container.mainContext
        let existing = (try? context.fetch(FetchDescriptor<CarTrip>())) ?? []
        let decisions = TripImport.decide(
            incoming: file.trips.map { TripImport.Item(uid: $0.uid, start: $0.start, end: $0.end, virtual: $0.virtual ?? false) },
            existing: existing.map { TripImport.Item(uid: $0.uid, start: $0.start, end: $0.end, virtual: $0.isVirtual) })
        var summary = Summary()
        let correction = file.fuelCorrection > 0 ? file.fuelCorrection : 1
        for (trip, decision) in zip(file.trips, decisions) {
            switch decision {
            case .sameTrip, .overlapsRecorded:
                summary.skipped += 1
                continue
            case .replacesVirtual(let uid):
                for old in existing where old.uid == uid { context.delete(old) }
                summary.replaced += 1
            case .insert:
                summary.added += 1
            }
            context.insert(make(trip, correction: correction))
            if let stats = trip.speeding { SpeedingStore.shared.importResult(stats, uid: trip.uid) }
        }
        try? context.save()
        // Заправки с другого телефона — если таких ещё нет.
        let known = Set(FuelStore.shared.fills.map(\.id))
        for fill in file.fuelFills where !known.contains(fill.id) {
            FuelStore.shared.add(fill)
            summary.fills += 1
        }
        FuelStore.shared.recompute()
        return summary
    }

    /// Литры в файле — с поправкой телефона-источника; в базе хранятся по оценке без поправки.
    private static func make(_ source: DetailedExport.Trip, correction: Double) -> CarTrip {
        let trip = CarTrip(start: source.start, end: source.end)
        trip.uid = source.uid
        trip.startPlace = source.startPlace
        trip.endPlace = source.endPlace
        trip.note = source.note
        trip.distanceObdKm = source.distanceObdKm
        trip.distanceGpsKm = source.distanceGpsKm
        trip.distanceManualKm = source.distanceManualKm
        trip.gpsOnly = source.gpsOnly
        trip.fuelLiters = source.fuelLitersEstimated ?? source.fuelLiters.map { $0 / correction }
        trip.fuelPrice = source.fuelPricePerLiter
        trip.maxSpeed = source.maxSpeedKmh
        trip.coolantC = source.coolantC
        trip.odoStartKm = source.odometerStartKm
        trip.odoEndKm = source.odometerEndKm
        trip.fuelLevelStart = source.fuelLevelStart
        trip.fuelLevelEnd = source.fuelLevelEnd
        trip.track = source.track
        trip.samples = source.samples
        trip.segments = source.segments
        if let speeds = source.speeds { trip.speeds = speeds }
        trip.isVirtual = source.virtual ?? false
        return trip
    }
}
