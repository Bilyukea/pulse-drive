import Foundation

/// Пробег поездки: какой из способов подсчёта главный.
enum TripDistance {
    /// Ручная правка → разница одометра → расчётный пробег.
    static func best(manualKm: Double?, odoStartKm: Double?, odoEndKm: Double?, computedKm: Double) -> Double {
        if let manualKm { return manualKm }
        if let odoStartKm, let odoEndKm, odoEndKm >= odoStartKm, odoEndKm - odoStartKm < 3000 {
            // Одометр считает целыми километрами: на коротких поездках расчёт точнее.
            let byOdo = odoEndKm - odoStartKm
            return abs(byOdo - computedKm) <= 1.5 ? computedKm : byOdo
        }
        return computedKm
    }

    /// Расчётный пробег без одометра и ручных правок: адаптер, иначе GPS.
    static func computed(obdKm: Double, gpsKm: Double) -> Double {
        obdKm > 0 ? obdKm : gpsKm
    }
}

/// Готовая к записи в журнал поездка — всё, что попадёт в `CarTrip`, без SwiftData.
struct TripRecord: Equatable {
    var uid: String
    var start: Date
    var end: Date
    var distanceObdKm = 0.0
    var distanceGpsKm = 0.0
    var distanceManualKm: Double?
    var fuelLiters: Double?
    var maxSpeed = 0.0
    var odoStartKm: Double?
    var odoEndKm: Double?
    var coolantC: Double?
    var fuelLevelStart: Double?
    var fuelLevelEnd: Double?
    var track: [TripPoint] = []
    var speeds: [TripSpeedSample] = []
    var samples: [TripSample] = []
    var gpsOnly = false
    var note = ""
    var startPlace = ""
    var endPlace = ""
    /// Участки пробега; пусто — поездка записана до Lab 0.2.
    var segments: [TripSegment] = []
    /// Цена топлива за литр на момент поездки.
    var fuelPrice: Double?

    static let trackLimit = 3000
    static let speedLimit = 1200
    static let sampleLimit = 3600

    /// Из законченного черновика.
    init(draft: TripDraft, uid: String, odoEnd: Double?) {
        self.uid = uid
        start = draft.start
        end = draft.lastAlive
        // Пробег «по адаптеру» — с участками GPS там, где адаптер молчал (как в версии 1.7).
        distanceObdKm = draft.hasObdSpeed ? draft.distanceKm : 0
        distanceGpsKm = draft.distanceGps
        fuelLiters = draft.hasFuel ? draft.fuelLiters : nil
        maxSpeed = draft.maxSpeed
        odoStartKm = draft.odoStart
        odoEndKm = odoEnd
        coolantC = draft.coolant
        fuelLevelStart = draft.fuelLevelStart
        fuelLevelEnd = draft.fuelLevelEnd
        track = Series.thin(draft.track, limit: Self.trackLimit)
        speeds = Series.thin(draft.speeds, limit: Self.speedLimit)
        samples = Series.thin(draft.samples, limit: Self.sampleLimit)
        gpsOnly = !draft.hasObdSpeed
        var closed = draft
        closed.upgradeLegacy()
        segments = closed.segments ?? []
    }

    init(uid: String, start: Date, end: Date) {
        self.uid = uid
        self.start = start
        self.end = end
    }

    /// Поездка достаточно длинная, чтобы попасть в журнал.
    func isLongEnough(minKm: Double) -> Bool { max(distanceObdKm, distanceGpsKm) >= minKm }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    var computedKm: Double {
        segments.isEmpty ? TripDistance.computed(obdKm: distanceObdKm, gpsKm: distanceGpsKm) : TripSegments.km(segments)
    }

    /// Участки, а для старой поездки — весь её пробег одним участком.
    var effectiveSegments: [TripSegment] {
        guard segments.isEmpty else { return segments }
        return TripSegments.legacy(obdKm: gpsOnly ? 0 : distanceObdKm, gpsKm: distanceGpsKm,
                                   duration: duration, fuelLiters: fuelLiters)
    }

    var distanceKm: Double {
        TripDistance.best(manualKm: distanceManualKm, odoStartKm: odoStartKm, odoEndKm: odoEndKm, computedKm: computedKm)
    }

    /// Расход на 100 км с поправочным коэффициентом; nil — нет данных или поездка слишком короткая.
    func litersPer100(factor: Double) -> Double? {
        TripSegments.litersPer100(fuelLiters: fuelLiters, factor: factor, segments: segments, distanceKm: distanceKm)
    }

    /// Расход измерен не на всём пути (часть поездки шла по GPS без адаптера).
    var fuelIsPartial: Bool { TripSegments.fuelIsPartial(segments) }

    /// Склейка с поездкой, которая шла сразу после этой (например, остановка на заправке посреди дороги).
    func merged(with second: TripRecord) -> TripRecord {
        var first = self
        let manual = first.distanceManualKm != nil || second.distanceManualKm != nil
        let totalKm = first.distanceKm + second.distanceKm
        let shift = second.start.timeIntervalSince(first.start)
        first.track = Series.thin(
            first.track + second.track.map { TripPoint(t: $0.t + shift, lat: $0.lat, lon: $0.lon, kmh: $0.kmh) },
            limit: Self.trackLimit)
        first.speeds = Series.thin(
            first.speeds + second.speeds.map { TripSpeedSample(t: $0.t + shift, kmh: $0.kmh) }, limit: Self.speedLimit)
        first.samples = Series.thin(
            first.samples + second.samples.map { TripSample(t: $0.t + shift, kmh: $0.kmh, rpm: $0.rpm, lph: $0.lph, alt: $0.alt) },
            limit: Self.sampleLimit)
        // Участки ставятся друг за другом: пробег каждой части сохраняется, каким бы способом он ни был посчитан (B3).
        first.segments = TripSegments.merged(first.effectiveSegments, second.effectiveSegments, shift: shift)
        first.distanceObdKm = first.gpsOnly && second.gpsOnly ? 0 : computedKm + second.computedKm
        first.gpsOnly = first.gpsOnly && second.gpsOnly
        first.distanceGpsKm += second.distanceGpsKm
        if first.fuelLiters != nil || second.fuelLiters != nil {
            first.fuelLiters = (first.fuelLiters ?? 0) + (second.fuelLiters ?? 0)
        }
        first.maxSpeed = max(first.maxSpeed, second.maxSpeed)
        first.odoEndKm = second.odoEndKm
        first.coolantC = second.coolantC ?? first.coolantC
        first.fuelLevelEnd = second.fuelLevelEnd ?? first.fuelLevelEnd
        first.end = second.end
        if !second.endPlace.isEmpty { first.endPlace = second.endPlace }
        if !second.note.isEmpty {
            first.note = first.note.isEmpty ? second.note : first.note + "; " + second.note
        }
        if manual { first.distanceManualKm = totalKm }
        return first
    }
}
