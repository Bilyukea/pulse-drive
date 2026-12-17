import Foundation

/// Поездка, которая записывается прямо сейчас. Раз в полминуты сохраняется в файл,
/// чтобы не потеряться, если система выгрузит приложение посреди дороги.
///
/// Пробег копится участками (`TripSegment`): пока адаптер отвечает — по его скорости, когда молчит — по GPS.
/// Отрезок GPS сначала «ждёт» (`pendingGpsKm`): если адаптер ответит вовремя, отрезок уже покрыт его скоростью
/// и GPS не добавляется; если нет — отрезок уходит в участок GPS. Так каждый километр считается ровно один раз.
struct TripDraft: Codable {
    var start: Date
    /// Когда двигатель последний раз работал (или машина ехала).
    var lastAlive: Date
    /// Пробег только по скорости с адаптера, км.
    var distanceObd = 0.0
    /// Пробег по всему треку GPS, км (для сверки с адаптером).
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
    /// Не используется с Lab 0.2; оставлено, чтобы черновики версии 1.7 читались как раньше.
    var gpsAtLastSample = 0.0
    // Последние значения с адаптера — для журнала параметров и фильтра GPS
    var lastObdAt: Date?
    var lastRPM: Double?
    var lastLph: Double?
    var lastAltitude: Double?

    // MARK: Lab 0.2 — необязательные поля: черновик версии 1.7 читается, они там просто пустые.

    /// Постоянный номер поездки: под ним она попадёт в журнал, и повторная запись не создаст дубль.
    var tripID: String? = UUID().uuidString
    /// Участки пробега. nil — черновик версии 1.7 (до `upgradeLegacy`).
    var segments: [TripSegment]? = []
    /// Пробег GPS после последнего ответа адаптера, который, вероятно, покроет адаптер, км.
    var pendingGpsKm: Double?
    /// С какого момента скорость с адаптера интегрируется без разрывов, секунды от начала поездки.
    var obdRunStart: Double?
    /// До какого момента GPS видел езду (не медленнее `gpsDrivingKmh`), секунды от начала поездки.
    var gpsDrivingUntil: Double?
    /// Сколько литров (с поправочным коэффициентом) уже вычтено из расчётного остатка в баке.
    var fuelDeducted: Double? = 0

    /// Скорость по GPS, с которой считаем, что машина едет (а не человек идёт пешком), км/ч.
    static let gpsDrivingKmh = 15.0
    /// Сколько секунд после последней «езды» по GPS ещё засчитывать пробег GPS (светофор, пробка).
    static let gpsDrivingHold = 60.0
    /// Разрыв в ответах адаптера длиннее этого (с) скорость не интегрирует — его покрывает GPS.
    static let obdGap = 10.0

    /// Пробег на сейчас, км.
    var distanceKm: Double {
        if let segments { return TripSegments.km(segments) }
        return hasObdSpeed && distanceObd > 0 ? distanceObd : distanceGps
    }

    /// Скорость с адаптера, если она свежая (не старше 3 с).
    func freshObdSpeed(at date: Date) -> Double? {
        guard let lastObdAt, let lastSpeed, abs(date.timeIntervalSince(lastObdAt)) <= 3 else { return nil }
        return lastSpeed
    }

    /// Новый отсчёт с адаптера: скорость (км/ч), расход воздуха (г/с), обороты.
    mutating func addSample(speed: Double, maf: Double?, rpm: Double?, at now: Date) {
        hasObdSpeed = true
        let t = now.timeIntervalSince(start)
        if let last = lastSampleAt, let previous = lastSpeed, now.timeIntervalSince(last) > 0,
           now.timeIntervalSince(last) <= Self.obdGap {
            let dt = now.timeIntervalSince(last)
            let km = (previous + speed) / 2 * dt / 3600
            distanceObd += km
            var liters: Double?
            if let maf {
                liters = OBDMath.fuelRate(mafGramsPerSecond: maf) * dt
                fuelLiters += liters ?? 0
                hasFuel = true
            }
            // Этот отрезок покрыт скоростью адаптера: GPS за него не добавляем.
            pendingGpsKm = nil
            credit(.obd, km: km, fuel: liters, from: t - dt, to: t)
        } else {
            // Первый отсчёт или разрыв связи: то, что GPS проехал после прошлого отсчёта, адаптер не покрыл.
            flushPendingGps(to: t)
            obdRunStart = t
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

    /// Адаптер сообщил, что двигатель не работает: дальше GPS-пробег не засчитывается, пока машина снова не поедет.
    mutating func noteEngineOff(at date: Date) {
        let t = date.timeIntervalSince(start)
        gpsDrivingUntil = min(gpsDrivingUntil ?? t, t)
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
        if gpsSpeed >= 0, gpsSpeed * 3.6 >= Self.gpsDrivingKmh {
            gpsDrivingUntil = max(gpsDrivingUntil ?? t, t + Self.gpsDrivingHold)
        }
        guard let point = filter.add(t: t, lat: lat, lon: lon, accuracy: accuracy,
                                     gpsSpeed: gpsSpeed, obdSpeed: obd) else { return false }
        if let last = track.last {
            let km = OBDMath.haversineKm(lat1: last.lat, lon1: last.lon, lat2: point.lat, lon2: point.lon)
            let dt = t - last.t
            if dt > 0, km / (dt / 3600) < 250 {
                distanceGps += km
                creditGps(km, from: last.t, to: t)
            }
        }
        track.append(point)
        return (point.kmh ?? 0) >= 3
    }

    /// Закончить поездку: отрезок GPS, который ждал адаптер, уже никто не покроет.
    mutating func close() {
        guard let end = track.last?.t else { return }
        flushPendingGps(to: end)
    }

    /// Черновик версии 1.7 после обновления: весь пробег до этого момента — один участок.
    mutating func upgradeLegacy() {
        if tripID == nil { tripID = UUID().uuidString }
        if segments == nil {
            let t = lastAlive.timeIntervalSince(start)
            let legacyKm = hasObdSpeed && distanceObd > 0 ? distanceObd : distanceGps
            segments = TripSegments.legacy(obdKm: hasObdSpeed ? legacyKm : 0, gpsKm: legacyKm, duration: t,
                                           fuelLiters: hasFuel ? fuelLiters : nil)
        }
    }

    // MARK: - Участки

    /// Отрезок GPS: ждёт адаптер, уходит в участок GPS или не засчитывается вовсе.
    private mutating func creditGps(_ km: Double, from t0: Double, to t1: Double) {
        // Поездка без адаптера (ручная запись по GPS) — засчитывается весь трек, как в версии 1.7.
        // С адаптером — только пока GPS видит езду, чтобы не засчитать прогулку от машины пешком.
        guard !hasObdSpeed || (gpsDrivingUntil ?? -1) >= t1 else { return }
        guard let lastObdAt, let runStart = obdRunStart else {
            credit(.gps, km: km, fuel: nil, from: t0, to: t1)
            return
        }
        let lastObd = lastObdAt.timeIntervalSince(start)
        if t1 - lastObd > Self.obdGap {
            // Адаптер молчит дольше разрыва: всё, что ждало, — уже участок GPS.
            flushPendingGps(to: t0)
            credit(.gps, km: km, fuel: nil, from: t0, to: t1)
            return
        }
        // Часть отрезка до начала непрерывной работы адаптера им не покрыта.
        let uncovered = t1 > t0 ? min(1, max(0, (runStart - t0) / (t1 - t0))) : 0
        if uncovered > 0 { credit(.gps, km: km * uncovered, fuel: nil, from: t0, to: min(t1, runStart)) }
        pendingGpsKm = (pendingGpsKm ?? 0) + km * (1 - uncovered)
    }

    private mutating func flushPendingGps(to t: Double) {
        guard let pending = pendingGpsKm, pending > 0 else {
            pendingGpsKm = nil
            return
        }
        pendingGpsKm = nil
        let from = lastObdAt.map { $0.timeIntervalSince(start) } ?? t
        credit(.gps, km: pending, fuel: nil, from: min(from, t), to: t)
    }

    private mutating func credit(_ source: TripSegment.Source, km: Double, fuel: Double?, from t0: Double, to t1: Double) {
        guard km > 0 || fuel != nil else { return }
        var list = segments ?? []
        if var last = list.last, last.source == source, t0 - last.end <= 30 {
            last.end = max(last.end, t1)
            last.km += km
            if let fuel { last.fuelLiters = (last.fuelLiters ?? 0) + fuel }
            list[list.count - 1] = last
        } else {
            list.append(TripSegment(source: source, start: t0, end: t1, km: km, fuelLiters: fuel))
        }
        segments = list
    }
}
