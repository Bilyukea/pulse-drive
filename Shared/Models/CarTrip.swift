import Foundation
import SwiftData

/// Поездка на машине из журнала пробегов: записывается сама по адаптеру OBD2 и GPS телефона.
@Model
final class CarTrip {
    var uid: String = UUID().uuidString
    var start: Date = Date()
    var end: Date = Date()
    /// Пробег по скорости с адаптера, км; 0 — адаптер скорость не отдавал.
    var distanceObdKm: Double = 0
    /// Пробег по треку GPS, км; 0 — GPS не было.
    var distanceGpsKm: Double = 0
    /// Пробег, исправленный вручную; nil — берётся расчётный.
    var distanceManualKm: Double?
    /// Оценка израсходованного топлива, л (по расходу воздуха, без поправки); nil — датчик не отдаётся.
    var fuelLiters: Double?
    /// Максимальная скорость, км/ч.
    var maxSpeed: Double = 0
    /// Показания одометра машины в начале и в конце, км; nil — машина их не отдала.
    var odoStartKm: Double?
    var odoEndKm: Double?
    /// Температура охлаждающей жидкости в конце поездки, °C.
    var coolantC: Double?
    /// Уровень топлива в начале и в конце, %.
    var fuelLevelStart: Double?
    var fuelLevelEnd: Double?
    /// Откуда и куда — адрес или название места.
    var startPlace: String = ""
    var endPlace: String = ""
    var note: String = ""
    /// Маршрут: [TripPoint] в JSON.
    var trackData: Data = Data()
    /// Посекундная скорость (прорежённая): [TripSpeedSample] в JSON. Очищается через 90 дней.
    var speedData: Data = Data()
    /// Журнал параметров движения: [TripSample] в JSON. Очищается через 90 дней.
    var samplesData: Data = Data()
    /// Поездка записана вручную по GPS (без адаптера).
    var gpsOnly: Bool = false

    init(start: Date = Date(), end: Date = Date()) {
        self.start = start
        self.end = end
    }

    var track: [TripPoint] {
        get { (try? JSONDecoder().decode([TripPoint].self, from: trackData)) ?? [] }
        set { trackData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    var samples: [TripSample] {
        get { (try? JSONDecoder().decode([TripSample].self, from: samplesData)) ?? [] }
        set { samplesData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    /// Трек без дребезга позиционирования — для карты.
    var cleanTrack: [TripPoint] { TrackCleaner.clean(track) }

    var speeds: [TripSpeedSample] {
        get { (try? JSONDecoder().decode([TripSpeedSample].self, from: speedData)) ?? [] }
        set { speedData = (try? JSONEncoder().encode(newValue)) ?? Data() }
    }

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    /// Пробег поездки, км: ручная правка → разница одометра → скорость с адаптера → GPS.
    var distanceKm: Double {
        TripDistance.best(manualKm: distanceManualKm, odoStartKm: odoStartKm, odoEndKm: odoEndKm,
                          computedKm: distanceComputedKm)
    }

    /// Расчётный пробег без одометра и ручных правок.
    var distanceComputedKm: Double { TripDistance.computed(obdKm: distanceObdKm, gpsKm: distanceGpsKm) }

    /// Адаптер и GPS расходятся больше чем на 5 % (и больше чем на 300 м).
    var distanceMismatch: Bool {
        guard distanceObdKm > 0, distanceGpsKm > 0 else { return false }
        let delta = abs(distanceObdKm - distanceGpsKm)
        return delta > 0.3 && delta / max(distanceObdKm, distanceGpsKm) > 0.05
    }

    /// Средняя скорость, км/ч.
    var avgSpeed: Double { duration > 0 ? distanceKm / (duration / 3600) : 0 }

    /// Расход топлива с поправочным коэффициентом, л.
    func fuel(factor: Double) -> Double? { fuelLiters.map { $0 * factor } }

    /// Расход на 100 км; nil — нет данных или поездка слишком короткая.
    func fuelPer100(factor: Double) -> Double? {
        guard let liters = fuel(factor: factor), distanceKm >= 0.5 else { return nil }
        return liters / distanceKm * 100
    }
}

extension CarTrip {
    /// Перенести в модель готовую запись из PulseCore. Места (откуда и куда) и заметка берутся из записи,
    /// только если там они есть.
    func fill(from record: TripRecord) {
        uid = record.uid
        start = record.start
        end = record.end
        distanceObdKm = record.distanceObdKm
        distanceGpsKm = record.distanceGpsKm
        distanceManualKm = record.distanceManualKm
        fuelLiters = record.fuelLiters
        maxSpeed = record.maxSpeed
        odoStartKm = record.odoStartKm
        odoEndKm = record.odoEndKm
        coolantC = record.coolantC
        fuelLevelStart = record.fuelLevelStart
        fuelLevelEnd = record.fuelLevelEnd
        track = record.track
        speeds = record.speeds
        samples = record.samples
        gpsOnly = record.gpsOnly
        if !record.note.isEmpty { note = record.note }
    }

    /// Запись PulseCore с данными этой поездки (для склейки и проверок).
    var record: TripRecord {
        var record = TripRecord(uid: uid, start: start, end: end)
        record.distanceObdKm = distanceObdKm
        record.distanceGpsKm = distanceGpsKm
        record.distanceManualKm = distanceManualKm
        record.fuelLiters = fuelLiters
        record.maxSpeed = maxSpeed
        record.odoStartKm = odoStartKm
        record.odoEndKm = odoEndKm
        record.coolantC = coolantC
        record.fuelLevelStart = fuelLevelStart
        record.fuelLevelEnd = fuelLevelEnd
        record.track = track
        record.speeds = speeds
        record.samples = samples
        record.gpsOnly = gpsOnly
        record.note = note
        return record
    }
}
