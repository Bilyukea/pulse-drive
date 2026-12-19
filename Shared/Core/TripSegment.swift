import Foundation

/// Участок поездки, пробег которого посчитан одним способом: по скорости с адаптера или по треку GPS.
///
/// Поездка — последовательность участков. Пока адаптер отвечает, пробег идёт по его скорости; когда он молчит,
/// тот же отрезок времени покрывает GPS. Каждый километр учтён ровно один раз, а при склейке поездок
/// участки просто ставятся друг за другом.
struct TripSegment: Codable, Hashable {
    enum Source: String, Codable {
        case obd
        case gps
    }

    var source: Source
    /// Начало и конец участка, секунды от начала поездки.
    var start: Double
    var end: Double
    var km: Double
    /// Топливо за участок, л (без поправочного коэффициента); nil — расход на участке не измерялся.
    var fuelLiters: Double?
}

enum TripSegments {
    /// Пробег по участкам, км.
    static func km(_ segments: [TripSegment]) -> Double {
        segments.reduce(0) { $0 + $1.km }
    }

    /// Пробег участков, где измерялся расход, км — по нему считается расход на 100 км.
    static func fueledKm(_ segments: [TripSegment]) -> Double {
        segments.filter { $0.fuelLiters != nil }.reduce(0) { $0 + $1.km }
    }

    /// Топливо по участкам, л; nil — расход не измерялся нигде.
    static func fuelLiters(_ segments: [TripSegment]) -> Double? {
        let measured = segments.compactMap(\.fuelLiters)
        return measured.isEmpty ? nil : measured.reduce(0, +)
    }

    /// Есть участки движения без измерения расхода (больше 300 м): расход за поездку неполный.
    static func fuelIsPartial(_ segments: [TripSegment]) -> Bool {
        segments.contains { $0.fuelLiters == nil && $0.km > 0.3 } && fuelLiters(segments) != nil
    }

    /// Участок для поездки, записанной до появления участков: весь пробег одним куском.
    static func legacy(obdKm: Double, gpsKm: Double, duration: Double, fuelLiters: Double?) -> [TripSegment] {
        let useObd = obdKm > 0
        let km = useObd ? obdKm : gpsKm
        guard km > 0 || duration > 0 else { return [] }
        return [TripSegment(source: useObd ? .obd : .gps, start: 0, end: max(0, duration), km: km,
                            fuelLiters: useObd ? fuelLiters : nil)]
    }

    /// Склейка двух поездок: участки второй сдвигаются на разницу начал и ставятся после участков первой.
    static func merged(_ first: [TripSegment], _ second: [TripSegment], shift: Double) -> [TripSegment] {
        first + second.map {
            TripSegment(source: $0.source, start: $0.start + shift, end: $0.end + shift, km: $0.km, fuelLiters: $0.fuelLiters)
        }
    }

    /// Расход на 100 км с поправкой. Если расход измерен не на всём пути — по пробегу участков, где измерялся,
    /// иначе по пробегу поездки (с учётом одометра и ручной правки). nil — нет данных или меньше 0,5 км.
    static func litersPer100(fuelLiters: Double?, factor: Double, segments: [TripSegment], distanceKm: Double) -> Double? {
        guard let fuelLiters else { return nil }
        let km = fuelIsPartial(segments) ? fueledKm(segments) : distanceKm
        guard km >= 0.5 else { return nil }
        return fuelLiters * factor / km * 100
    }

    static func encode(_ segments: [TripSegment]) -> Data {
        (try? JSONEncoder().encode(segments)) ?? Data()
    }

    static func decode(_ data: Data) -> [TripSegment] {
        guard !data.isEmpty else { return [] }
        return (try? JSONDecoder().decode([TripSegment].self, from: data)) ?? []
    }
}
