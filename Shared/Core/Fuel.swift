import Foundation

/// Заправка: полный бак или долив. Литры у полного бака — сколько залито (для поправки расхода), могут быть неизвестны.
struct FuelFill: Codable, Equatable, Identifiable {
    var id = UUID()
    var date: Date
    /// Залито, л (у первого «полного бака» обычно неизвестно).
    var liters: Double?
    var full: Bool
}

/// Остаток топлива по журналу: от последнего «полного бака» отнимается израсходованное по оценке расхода
/// (с поправкой), долив прибавляется. Объём для расчёта задаёт владелец (у него 50 л из 55 по паспорту).
enum FuelMath {
    /// Поездка для расчёта: когда началась и сколько топлива по оценке без поправки (nil — расход неизвестен).
    struct TripFuel: Equatable {
        var start: Date
        var km: Double
        var rawLiters: Double?
        /// Литры не измерены, а оценены (поездка без записи) — в остаток идут, в средний расход и поправку нет.
        var estimated = false
    }

    struct Remaining: Equatable {
        /// Остаток, л.
        var liters: Double
        /// Последний «полный бак».
        var since: Date
        /// Километров с последнего «полного бака» без оценки расхода (поездки без адаптера) — остаток завышен.
        var unknownKm: Double
    }

    /// Остаток после последнего «полного бака»; nil — «полный бак» ещё не отмечен.
    /// `current` — израсходовано в идущей поездке (уже с поправкой).
    static func remaining(capacity: Double, fills: [FuelFill], trips: [TripFuel], factor: Double,
                          current: Double = 0) -> Remaining? {
        guard capacity > 0, let full = fills.filter(\.full).max(by: { $0.date < $1.date }) else { return nil }
        // По времени: поездки убавляют, долив прибавляет (не больше объёма бака).
        enum Step { case fill(Double), trip(Double) }
        var steps: [(Date, Step)] = fills.filter { !$0.full && $0.date > full.date }.map { ($0.date, Step.fill($0.liters ?? 0)) }
        var unknownKm = 0.0
        for trip in trips where trip.start >= full.date {
            if let raw = trip.rawLiters { steps.append((trip.start, Step.trip(raw * factor))) } else { unknownKm += trip.km }
        }
        var liters = capacity
        for (_, step) in steps.sorted(by: { $0.0 < $1.0 }) {
            switch step {
            case .fill(let added): liters = min(capacity, liters + added)
            case .trip(let used): liters = max(0, liters - used)
            }
        }
        liters -= current
        return Remaining(liters: max(0, liters), since: full.date, unknownKm: unknownKm)
    }

    /// Сколько, по расчёту, оставалось в баке перед заправкой: всё, что было до неё (заправки и поездки).
    /// nil — до неё не было ни одного «полного бака», считать не от чего.
    static func before(_ fill: FuelFill, capacity: Double, fills: [FuelFill], trips: [TripFuel], factor: Double) -> Double? {
        remaining(capacity: capacity, fills: fills.filter { $0.date < fill.date },
                  trips: trips.filter { $0.start < fill.date }, factor: factor)?.liters
    }

    /// Запас хода, км: остаток делить на средний расход последних поездок (до `recentKm` км).
    static func range(liters: Double, trips: [TripFuel], factor: Double, recentKm: Double = 300) -> Double? {
        var km = 0.0
        var used = 0.0
        for trip in trips.sorted(by: { $0.start > $1.start }) where !trip.estimated {
            guard let raw = trip.rawLiters, trip.km > 0 else { continue }
            km += trip.km
            used += raw * factor
            if km >= recentKm { break }
        }
        guard km >= 20, used > 0 else { return nil }
        return liters / (used / km * 100) * 100
    }

    /// Поправка расхода по двум «полным бакам»: залито между ними (долив плюс последний полный) делить на
    /// оценку расхода без поправки за это время. Нужен расход хотя бы на 90 % пути и не меньше 5 литров оценки.
    struct Calibration: Equatable {
        var factor: Double
        var poured: Double
        var estimated: Double
        var km: Double
    }

    static func calibration(fills: [FuelFill], trips: [TripFuel]) -> Calibration? {
        let fulls = fills.filter(\.full).sorted { $0.date < $1.date }
        guard fulls.count >= 2, let last = fulls.last, let lastPoured = last.liters, lastPoured > 0 else { return nil }
        let previous = fulls[fulls.count - 2]
        let between = fills.filter { !$0.full && $0.date > previous.date && $0.date < last.date }
        let poured = lastPoured + between.compactMap(\.liters).reduce(0, +)
        let window = trips.filter { $0.start >= previous.date && $0.start < last.date }
        let km = window.map(\.km).reduce(0, +)
        let measured = window.filter { $0.rawLiters != nil && !$0.estimated }
        let knownKm = measured.map(\.km).reduce(0, +)
        // Путь без измеренного расхода (до 10 %) досчитывается тем же расходом, иначе поправка завышается.
        let measuredLiters = measured.compactMap(\.rawLiters).reduce(0, +)
        guard km > 0, knownKm > 0, knownKm / km >= 0.9 else { return nil }
        let estimated = measuredLiters * km / knownKm
        guard estimated >= 5 else { return nil }
        return Calibration(factor: min(max(poured / estimated, 0.5), 2), poured: poured, estimated: estimated, km: km)
    }
}
