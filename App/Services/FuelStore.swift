import Foundation
import SwiftData

/// Заправки и расчётный остаток топлива. Остаток считается по журналу от последнего «полного бака»
/// (бак для расчёта — 50 л по решению владельца) и пишется в прибор «Остаток топлива».
final class FuelStore: ObservableObject {
    static let shared = FuelStore()
    static let capacityKey = "car.tankCapacity"
    static let defaultCapacity = 50.0

    /// Объём бака для расчёта, л.
    static var capacity: Double {
        let stored = UserDefaults.standard.double(forKey: capacityKey)
        return stored > 0 ? stored : defaultCapacity
    }

    @Published private(set) var fills: [FuelFill] = []
    @Published private(set) var remaining: FuelMath.Remaining?
    @Published private(set) var rangeKm: Double?
    /// Сколько, по расчёту, оставалось в баке перед каждой заправкой (ключ — id заправки).
    @Published private(set) var beforeFill: [UUID: Double] = [:]
    /// Сообщение о последней поправке расхода.
    @Published private(set) var calibrationNote: String?

    private let url: URL

    private init() {
        let folder = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        url = folder.appendingPathComponent("fuel-fills.json")
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode([FuelFill].self, from: data) {
            fills = saved
        }
    }

    /// Заправка. У полного бака с известными литрами — заодно уточнить поправку расхода по двум полным бакам.
    @MainActor
    func add(_ fill: FuelFill) {
        fills.append(fill)
        fills.sort { $0.date < $1.date }
        save()
        if fill.full, fill.liters != nil, let calibration = FuelMath.calibration(fills: fills, trips: tripFuel(since: nil)) {
            UserDefaults.standard.set(calibration.factor, forKey: CarPrefs.fuelFactor)
            calibrationNote = "Между полными баками залито \(calibration.poured.short) л, по оценке ушло "
                + "\(calibration.estimated.short) л за \(Int(calibration.km.rounded())) км — поправка расхода "
                + "×\(calibration.factor.formatted(.number.precision(.fractionLength(2))))."
        }
        recompute()
    }

    @MainActor
    func delete(_ fill: FuelFill) {
        fills.removeAll { $0.id == fill.id }
        save()
        recompute()
    }

    /// Пересчитать остаток по журналу (после заправки, записи поездки, открытия экрана).
    @MainActor
    func recompute() {
        let factor = CarPrefs.fuelCorrection
        let since = fills.filter(\.full).map(\.date).max()
        let trips = tripFuel(since: since.map { $0.addingTimeInterval(-60 * 86400) })
        // Остаток перед каждой заправкой — по всем поездкам (заправки могут быть старше окна выше).
        let allTrips = tripFuel(since: nil)
        var before: [UUID: Double] = [:]
        for fill in fills {
            before[fill.id] = FuelMath.before(fill, capacity: Self.capacity, fills: fills, trips: allTrips, factor: factor)
        }
        beforeFill = before
        let service = CarTripService.shared
        let current = service.isRecording ? (service.liveFuelLiters ?? 0) : 0
        remaining = FuelMath.remaining(capacity: Self.capacity, fills: fills, trips: trips, factor: factor, current: current)
        if let remaining {
            rangeKm = FuelMath.range(liters: remaining.liters, trips: trips, factor: factor)
            // Прибор «Остаток топлива» и его убывание на ходу работают от этого числа.
            UserDefaults.standard.set(max(0.01, remaining.liters), forKey: CarPrefs.tankLiters)
        } else {
            rangeKm = nil
        }
    }

    @MainActor
    private func tripFuel(since: Date?) -> [FuelMath.TripFuel] {
        let context = MainStore.shared.container.mainContext
        var descriptor = FetchDescriptor<CarTrip>(sortBy: [SortDescriptor(\.start)])
        if let since { descriptor.predicate = #Predicate { $0.start >= since } }
        let trips = (try? context.fetch(descriptor)) ?? []
        return trips.map {
            FuelMath.TripFuel(start: $0.start, km: $0.distanceKm, rawLiters: $0.fuelLiters, estimated: $0.isVirtual)
        }
    }

    /// Поездки за последние 60 дней — для оценки расхода поездки без записи.
    @MainActor
    func recentTripFuel() -> [FuelMath.TripFuel] {
        tripFuel(since: Date().addingTimeInterval(-60 * 86400))
    }

    private func save() {
        if let data = try? JSONEncoder().encode(fills) { try? data.write(to: url, options: .atomic) }
    }
}
