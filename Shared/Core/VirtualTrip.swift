import Foundation

/// Поездка без записи (владелец, 30.12.2026): машину вёл кто-то другой, телефона в ней не было. Маршрут строится
/// по дорогам, время и расход оцениваются — чтобы пробег, одометр и остаток топлива шли без разрывов.
enum VirtualTrip {
    /// Порог «машину переставляли без записи»: следующая поездка началась дальше этого от конца предыдущей.
    static let gapMeters = 300.0
    /// Расход по умолчанию, если своих поездок с расходом ещё нет, л/100 км (без поправки).
    static let fallbackPer100 = 7.5

    /// Разрыв между концом одной поездки и началом следующей.
    struct Gap: Codable, Equatable {
        var fromLat: Double
        var fromLon: Double
        var fromName: String
        var toLat: Double
        var toLon: Double
        var toName: String
        /// Между какими моментами машину перегоняли.
        var after: Date
        var before: Date
        var meters: Double
    }

    /// Есть ли разрыв: начало новой поездки дальше `gapMeters` от конца предыдущей и между ними хотя бы 5 минут.
    static func gap(previousEnd: TripPoint?, previousEndDate: Date, previousName: String,
                    nextStart: TripPoint?, nextStartDate: Date, nextName: String) -> Gap? {
        guard let a = previousEnd, let b = nextStart, nextStartDate.timeIntervalSince(previousEndDate) >= 300 else {
            return nil
        }
        let meters = SpeedLimits.distance(a.lat, a.lon, b.lat, b.lon)
        guard meters > gapMeters else { return nil }
        return Gap(fromLat: a.lat, fromLon: a.lon, fromName: previousName, toLat: b.lat, toLon: b.lon,
                   toName: nextName, after: previousEndDate, before: nextStartDate, meters: meters)
    }

    /// Литры без поправки: средний расход последних настоящих поездок (до `recentKm` км) на длину маршрута.
    static func rawLiters(km: Double, recent: [FuelMath.TripFuel], recentKm: Double = 300) -> Double {
        var used = 0.0
        var driven = 0.0
        for trip in recent.sorted(by: { $0.start > $1.start }) where !trip.estimated {
            guard let raw = trip.rawLiters, trip.km > 0 else { continue }
            used += raw
            driven += trip.km
            if driven >= recentKm { break }
        }
        let per100 = driven >= 20 && used > 0 ? used / driven * 100 : fallbackPer100
        return km * per100 / 100
    }

    /// Трек по точкам маршрута: время распределяется по пройденному расстоянию равномерно, скорость — средняя.
    static func track(route: [(lat: Double, lon: Double)], duration: TimeInterval) -> [TripPoint] {
        guard route.count >= 2, duration > 0 else { return [] }
        var cumulative: [Double] = [0]
        for (a, b) in zip(route, route.dropFirst()) {
            cumulative.append(cumulative[cumulative.count - 1] + SpeedLimits.distance(a.lat, a.lon, b.lat, b.lon))
        }
        let total = cumulative.last ?? 0
        guard total > 0 else { return [] }
        let kmh = total / duration * 3.6
        return zip(route, cumulative).map { point, meters in
            TripPoint(t: meters / total * duration, lat: point.lat, lon: point.lon, kmh: kmh)
        }
    }

    /// Длительность: указанное окончание или время в пути по маршруту.
    static func duration(start: Date, end: Date?, expected: TimeInterval) -> TimeInterval {
        if let end, end > start { return end.timeIntervalSince(start) }
        return max(60, expected)
    }
}
