import Foundation

/// Поездка, которая записывается прямо сейчас. Раз в полминуты сохраняется в файл,
/// чтобы не потеряться, если система выгрузит приложение посреди дороги.
struct TripDraft: Codable {
    var start: Date
    /// Когда двигатель последний раз работал (или машина ехала).
    var lastAlive: Date
    var distanceObd = 0.0
    var distanceGps = 0.0
    var fuelLiters = 0.0
    var hasFuel = false
    var hasObdSpeed = false
    var maxSpeed = 0.0
    var odoStart: Double?
    var coolant: Double?
    var fuelLevelStart: Double?
    var fuelLevelEnd: Double?
    var track: [TripPoint] = []
    var speeds: [TripSpeedSample] = []
    /// Журнал параметров движения, раз в секунду.
    var samples: [TripSample] = []
    /// Фильтр дребезга GPS.
    var filter = TrackFilter()
    /// Запись начата вручную (по GPS); сама не заканчивается.
    var manual = false
    // Для интегрирования скорости
    var lastSampleAt: Date?
    var lastSpeed: Double?
    var gpsAtLastSample = 0.0
    // Последние значения с адаптера — для журнала параметров и фильтра GPS
    var lastObdAt: Date?
    var lastRPM: Double?
    var lastLph: Double?
    var lastAltitude: Double?

    /// Пробег на сейчас, км.
    var distanceKm: Double { hasObdSpeed && distanceObd > 0 ? distanceObd : distanceGps }

    /// Скорость с адаптера, если она свежая (не старше 3 с).
    func freshObdSpeed(at date: Date) -> Double? {
        guard let lastObdAt, let lastSpeed, abs(date.timeIntervalSince(lastObdAt)) <= 3 else { return nil }
        return lastSpeed
    }

    /// Новый отсчёт с адаптера: скорость (км/ч), расход воздуха (г/с), обороты.
    mutating func addSample(speed: Double, maf: Double?, rpm: Double?, at now: Date) {
        hasObdSpeed = true
        if let last = lastSampleAt, let previous = lastSpeed {
            let dt = now.timeIntervalSince(last)
            if dt > 0, dt <= 10 {
                distanceObd += (previous + speed) / 2 * dt / 3600
                if let maf {
                    fuelLiters += OBDMath.fuelRate(mafGramsPerSecond: maf) * dt
                    hasFuel = true
                }
            } else if dt > 10 {
                // Разрыв связи с адаптером: пробег за это время берём из GPS.
                distanceObd += max(0, distanceGps - gpsAtLastSample)
            }
        }
        lastSampleAt = now
        lastSpeed = speed
        lastObdAt = now
        lastRPM = rpm
        lastLph = maf.map { OBDMath.fuelRate(mafGramsPerSecond: $0) * 3600 }
        gpsAtLastSample = distanceGps
        maxSpeed = max(maxSpeed, speed)
        log(kmh: speed, at: now)
    }

    /// Запись в журнал параметров не чаще раза в секунду, скорость для графика — раз в 2 с.
    private mutating func log(kmh: Double?, at date: Date) {
        let t = date.timeIntervalSince(start)
        if (samples.last?.t ?? -10) + 1 <= t {
            let fresh = lastObdAt.map { abs(date.timeIntervalSince($0)) <= 3 } ?? false
            samples.append(TripSample(t: t, kmh: kmh, rpm: fresh ? lastRPM : nil,
                                      lph: fresh ? lastLph : nil, alt: lastAltitude))
        }
        if let kmh, (speeds.last?.t ?? -10) + 2 <= t {
            speeds.append(TripSpeedSample(t: t, kmh: kmh))
        }
    }

    /// Новая точка GPS. Проходит через фильтр дребезга; на стоянке трек не растёт.
    /// Возвращает true, если машина движется по GPS.
    @discardableResult
    mutating func addLocation(lat: Double, lon: Double, accuracy: Double, gpsSpeed: Double,
                              altitude: Double?, at date: Date) -> Bool {
        let t = date.timeIntervalSince(start)
        guard t >= 0 else { return false }
        if let altitude { lastAltitude = altitude }
        let obd = freshObdSpeed(at: date)
        // Адаптер молчит — скорость и журнал ведём по GPS.
        if obd == nil, gpsSpeed >= 0 {
            let kmh = gpsSpeed * 3.6
            maxSpeed = max(maxSpeed, kmh)
            log(kmh: kmh, at: date)
        }
        guard let point = filter.add(t: t, lat: lat, lon: lon, accuracy: accuracy,
                                     gpsSpeed: gpsSpeed, obdSpeed: obd) else { return false }
        if let last = track.last {
            let km = OBDMath.haversineKm(lat1: last.lat, lon1: last.lon, lat2: point.lat, lon2: point.lon)
            let dt = t - last.t
            if dt > 0, km / (dt / 3600) < 250 { distanceGps += km }
        }
        track.append(point)
        return (point.kmh ?? 0) >= 3
    }
}
