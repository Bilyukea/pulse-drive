import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Перевод координат в метры вокруг опорной точки (для коротких расстояний поездки этого достаточно).
struct LocalFrame: Codable {
    let lat0: Double
    let lon0: Double

    private static let metersPerDegreeLat = 110_540.0
    private var metersPerDegreeLon: Double { 111_320.0 * cos(lat0 * .pi / 180) }

    func xy(lat: Double, lon: Double) -> (x: Double, y: Double) {
        ((lon - lon0) * metersPerDegreeLon, (lat - lat0) * Self.metersPerDegreeLat)
    }

    func latLon(x: Double, y: Double) -> (lat: Double, lon: Double) {
        (lat0 + y / Self.metersPerDegreeLat, lon0 + x / metersPerDegreeLon)
    }
}

/// Фильтр точек GPS при записи поездки: убирает дребезг позиционирования.
///
/// - отбрасывает неточные точки (хуже 35 м; если точных нет дольше 15 с — хуже 65 м);
/// - на стоянке (скорость с адаптера или доплеровская скорость GPS меньше 3 км/ч) координату
///   не двигает вовсе — машина не «прыгает» через перекрёсток, пока стоит на светофоре;
/// - в движении сглаживает трек фильтром Калмана с постоянной скоростью.
struct TrackFilter: Codable {
    private var frame: LocalFrame?
    /// Состояние: x, y, vx, vy (м, м/с) и ковариации по осям x и y (pp, pv, vv).
    private var x = 0.0, y = 0.0, vx = 0.0, vy = 0.0
    private var px = [0.0, 0.0, 0.0]
    private var py = [0.0, 0.0, 0.0]
    private var started = false
    private var lastTime = 0.0
    private var lastAcceptedAt: Double?
    private var standing = false

    /// Ускорение, которое допускаем между точками (шум процесса), м/с².
    private static let accelNoise = 3.0

    /// Новая точка. `t` — секунды от начала поездки, `accuracy` — радиус погрешности, м,
    /// `gpsSpeed` — скорость GPS, м/с (меньше 0 — неизвестна), `obdSpeed` — скорость с адаптера, км/ч.
    /// Возвращает точку для трека или nil, если точку не пишем.
    mutating func add(t: Double, lat: Double, lon: Double, accuracy: Double,
                      gpsSpeed: Double, obdSpeed: Double?) -> TripPoint? {
        let limit = (lastAcceptedAt.map { t - $0 < 15 } ?? true) ? 35.0 : 65.0
        guard accuracy >= 0, accuracy <= limit else { return nil }
        lastAcceptedAt = t
        if frame == nil { frame = LocalFrame(lat0: lat, lon0: lon) }
        guard let frame else { return nil }
        let measured = frame.xy(lat: lat, lon: lon)
        let kmh: Double? = obdSpeed ?? (gpsSpeed >= 0 ? gpsSpeed * 3.6 : nil)
        let moving = kmh.map { $0 >= 3 } ?? true
        let variance = accuracy * accuracy

        guard started else {
            started = true
            x = measured.x
            y = measured.y
            px = [variance, 0, 25]
            py = [variance, 0, 25]
            lastTime = t
            return point(t: t, kmh: kmh)
        }
        let dt = max(0.01, t - lastTime)
        lastTime = t

        guard moving else {
            // Стоим: позицию держим, скорость обнуляем; пишем одну точку на всю стоянку.
            vx = 0
            vy = 0
            if standing { return nil }
            standing = true
            return point(t: t, kmh: 0)
        }
        standing = false

        // Прогноз и коррекция по каждой оси отдельно.
        (x, vx, px) = Self.step(pos: x, vel: vx, cov: px, measured: measured.x, variance: variance, dt: dt)
        (y, vy, py) = Self.step(pos: y, vel: vy, cov: py, measured: measured.y, variance: variance, dt: dt)
        return point(t: t, kmh: kmh)
    }

    private static func step(pos: Double, vel: Double, cov: [Double], measured: Double, variance: Double,
                             dt: Double) -> (Double, Double, [Double]) {
        let q = accelNoise * accelNoise
        // Прогноз: P = F P Fᵀ + Q
        var p = pos + vel * dt
        var v = vel
        var pp = cov[0] + 2 * dt * cov[1] + dt * dt * cov[2] + q * pow(dt, 4) / 4
        var pv = cov[1] + dt * cov[2] + q * pow(dt, 3) / 2
        var vv = cov[2] + q * dt * dt
        // Коррекция по измеренной координате
        let s = pp + variance
        let kp = pp / s
        let kv = pv / s
        let innovation = measured - p
        p += kp * innovation
        v += kv * innovation
        let oldPP = pp, oldPV = pv
        pp = (1 - kp) * oldPP
        pv = (1 - kp) * oldPV
        vv -= kv * oldPV
        return (p, v, [pp, pv, vv])
    }

    private func point(t: Double, kmh: Double?) -> TripPoint? {
        guard let frame else { return nil }
        let position = frame.latLon(x: x, y: y)
        return TripPoint(t: t, lat: position.lat, lon: position.lon, kmh: kmh)
    }
}

/// Очистка трека для показа на карте. Работает и для поездок, записанных до фильтра.
enum TrackCleaner {
    static func distance(_ a: TripPoint, _ b: TripPoint) -> Double {
        let frame = LocalFrame(lat0: a.lat, lon0: a.lon)
        let d = frame.xy(lat: b.lat, lon: b.lon)
        return (d.x * d.x + d.y * d.y).squareRoot()
    }

    private static func same(_ a: TripPoint, _ b: TripPoint) -> Bool { a.lat == b.lat && a.lon == b.lon }

    static func clean(_ points: [TripPoint]) -> [TripPoint] {
        guard points.count >= 3 else { return points }

        // 1. Скачки: неправдоподобная скорость до точки (больше 200 км/ч) и дубли ближе 2 м.
        var kept: [TripPoint] = [points[0]]
        for point in points.dropFirst() {
            let last = kept[kept.count - 1]
            let d = distance(last, point)
            let dt = point.t - last.t
            if dt > 0, d / dt * 3.6 > 200 { continue }
            if d < 2 { continue }
            kept.append(point)
        }

        // 2. Стоянки. Если у точки есть скорость (адаптер или GPS) — стоянка при скорости меньше 3 км/ч.
        //    Иначе — машина за окно ±10 с сместилась в среднем меньше чем на 1,5 м/с.
        //    Стоянку заменяем одной позицией (медиана), записанной на её начало и конец.
        let n = kept.count
        var still = [Bool](repeating: false, count: n)
        for k in 0..<n {
            if let kmh = kept[k].kmh {
                still[k] = kmh < 3
                continue
            }
            let t = kept[k].t
            var a = k, b = k
            while a > 0, kept[a - 1].t >= t - 10 { a -= 1 }
            while b < n - 1, kept[b + 1].t <= t + 10 { b += 1 }
            let span = kept[b].t - kept[a].t
            if span >= 8 { still[k] = distance(kept[a], kept[b]) / span < 1.5 }
        }
        var result: [TripPoint] = []
        var k = 0
        while k < n {
            guard still[k] else {
                result.append(kept[k])
                k += 1
                continue
            }
            var j = k
            while j < n, still[j] { j += 1 }
            let run = Array(kept[k..<j])
            if run.count >= 2, run[run.count - 1].t - run[0].t >= 5 {
                let lats = run.map(\.lat).sorted()
                let lons = run.map(\.lon).sorted()
                let lat = lats[lats.count / 2], lon = lons[lons.count / 2]
                result.append(TripPoint(t: run[0].t, lat: lat, lon: lon, kmh: 0))
                result.append(TripPoint(t: run[run.count - 1].t, lat: lat, lon: lon, kmh: 0))
            } else {
                result.append(contentsOf: run)
            }
            k = j
        }

        // 3. Зубцы: точка, после которой трек круто разворачивается назад (угол меньше 35°)
        //    на коротком плече, — это прыжок позиционирования, а не манёвр.
        let sharp = cos(35 * Double.pi / 180)
        var changed = true
        while changed, result.count > 2 {
            changed = false
            var index = 1
            while index < result.count - 1 {
                let a = result[index - 1], b = result[index], c = result[index + 1]
                let ab = distance(a, b), bc = distance(b, c), ac = distance(a, c)
                if ab > 0, bc > 0, min(ab, bc) < 80, !same(a, b), !same(b, c) {
                    let cosine = (ab * ab + bc * bc - ac * ac) / (2 * ab * bc)
                    if cosine > sharp {
                        result.remove(at: index)
                        changed = true
                        continue
                    }
                }
                index += 1
            }
        }

        // 4. Лёгкое сглаживание, не трогая концы и стоянки.
        var smooth = result
        if result.count > 2 {
            for index in 1..<(result.count - 1) {
                let a = result[index - 1], b = result[index], c = result[index + 1]
                if same(a, b) || same(b, c) { continue }
                smooth[index].lat = 0.25 * a.lat + 0.5 * b.lat + 0.25 * c.lat
                smooth[index].lon = 0.25 * a.lon + 0.5 * b.lon + 0.25 * c.lon
            }
        }
        return smooth
    }

    /// Позиция на треке в момент `t` (секунды от начала поездки) — для ползунка на карте.
    static func position(at t: Double, in track: [TripPoint]) -> (lat: Double, lon: Double)? {
        guard let first = track.first, let last = track.last else { return nil }
        if t <= first.t { return (first.lat, first.lon) }
        if t >= last.t { return (last.lat, last.lon) }
        var low = 0, high = track.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if track[mid].t <= t { low = mid } else { high = mid }
        }
        let a = track[low], b = track[high]
        let f = b.t > a.t ? (t - a.t) / (b.t - a.t) : 0
        return (a.lat + (b.lat - a.lat) * f, a.lon + (b.lon - a.lon) * f)
    }

    /// Скорость на отрезке трека, км/ч: записанная или по расстоянию и времени.
    static func speed(from a: TripPoint, to b: TripPoint) -> Double {
        if let kmh = b.kmh { return kmh }
        let dt = b.t - a.t
        return dt > 0 ? distance(a, b) / dt * 3.6 : 0
    }
}
