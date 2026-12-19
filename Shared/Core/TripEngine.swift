import Foundation

/// Один опрос адаптера: что машина ответила за цикл.
struct OBDReading: Equatable {
    var rpm: Double?
    var speed: Double?
    var maf: Double?
    var coolant: Double?
    var fuelLevel: Double?

    init(rpm: Double? = nil, speed: Double? = nil, maf: Double? = nil, coolant: Double? = nil, fuelLevel: Double? = nil) {
        self.rpm = rpm
        self.speed = speed
        self.maf = maf
        self.coolant = coolant
        self.fuelLevel = fuelLevel
    }

    /// Двигатель работает или машина едет.
    var isAlive: Bool { (rpm ?? 0) > 0 || (speed ?? 0) > 0 }
}

/// Точка GPS телефона.
struct GPSFix: Equatable {
    var lat: Double
    var lon: Double
    /// Радиус погрешности, м (меньше 0 — неизвестен).
    var accuracy: Double
    /// Скорость, м/с (меньше 0 — неизвестна).
    var speed: Double
    var altitude: Double?
    var at: Date
}

/// Почему поездка закончилась.
enum TripEndReason: String, Codable {
    /// Адаптер на связи и сообщает, что двигатель не работает дольше заданного времени.
    case engineOff
    /// Адаптер молчит, и машина не движется (по GPS) дольше заданного времени.
    case adapterSilent
    /// Владелец нажал «Закончить» (или закончил навигацию, начатую с записью).
    case manualStop
    /// Приложение перезапустилось, а поездка уже давно не продолжалась.
    case recovered
}

/// Движок поездки: решает, когда поездка начинается и заканчивается, и копит её данные.
///
/// Без Bluetooth, GPS, файлов и базы: на вход — события с явным временем, на выход — действия,
/// которые выполняет приложение (`CarTripService`). Поэтому весь жизненный цикл поездки проверяется
/// тестами на Linux и прогоняется симулятором на экране разработчика Lab.
struct TripEngine {
    struct Config {
        /// Сколько ждать после остановки двигателя (или пропажи адаптера), прежде чем закрыть поездку, с.
        var stopTimeout: TimeInterval = 180
        /// Ручная запись, найденная после перезапуска, продолжается, если прервалась не раньше чем столько назад, с.
        var manualResumeLimit: TimeInterval = 1800
        /// Как часто сохранять черновик на диск, с.
        var draftSaveInterval: TimeInterval = 30

        init(stopTimeout: TimeInterval = 180) {
            self.stopTimeout = stopTimeout
        }
    }

    enum Effect {
        /// Поездка началась: включить GPS, спросить одометр.
        case began(manual: Bool)
        /// Сохранить черновик на диск.
        case saveDraft
        /// Поездка закончилась: записать в журнал.
        case finished(TripDraft, TripEndReason)
    }

    var config: Config
    private(set) var draft: TripDraft?
    /// По последнему ответу адаптера двигатель работает.
    private(set) var engineAlive = false
    private var lastSave = Date.distantPast
    /// Связь с адаптером есть (по последнему событию).
    private var linkUp = false
    /// Когда адаптер последний раз ответил (любым ответом, в том числе «зажигание выключено»).
    private var lastReadingAt: Date?

    /// Адаптер не отвечает дольше этого (с) — считаем, что он молчит, и судим о движении по GPS.
    static let silenceAfter: TimeInterval = 10

    init(config: Config = Config()) {
        self.config = config
    }

    var isRecording: Bool { draft != nil }
    var isManual: Bool { draft?.manual == true }

    // MARK: - События

    /// Ответ адаптера за цикл опроса.
    mutating func obd(_ reading: OBDReading, at now: Date) -> [Effect] {
        var effects: [Effect] = []
        let alive = reading.isAlive
        engineAlive = alive
        linkUp = true
        lastReadingAt = now
        if !alive { draft?.noteEngineOff(at: now) }
        if alive {
            if draft == nil { effects += begin(at: now, manual: false) }
            draft?.lastAlive = now
            draft?.noteEngineRunning(at: now)
        }
        guard draft != nil else { return effects }
        if let speed = reading.speed {
            draft?.addSample(speed: speed, maf: reading.maf, rpm: reading.rpm, at: now)
        }
        if let coolant = reading.coolant { draft?.coolant = coolant }
        if let level = reading.fuelLevel {
            if draft?.fuelLevelStart == nil { draft?.fuelLevelStart = level }
            draft?.fuelLevelEnd = level
        }
        effects += saveIfDue(at: now)
        if !alive, draft?.manual != true, let last = draft?.lastAlive, now.timeIntervalSince(last) > config.stopTimeout {
            effects += finish(.engineOff)
        }
        return effects
    }

    /// Связь с адаптером пропала.
    mutating func linkLost(at now: Date) -> [Effect] {
        engineAlive = false
        linkUp = false
        guard draft != nil else { return [] }
        lastSave = now
        return [.saveDraft]
    }

    /// Новая точка GPS.
    mutating func gps(_ fix: GPSFix) -> [Effect] {
        guard draft != nil else { return [] }
        let moving = draft?.addLocation(lat: fix.lat, lon: fix.lon, accuracy: fix.accuracy, gpsSpeed: fix.speed,
                                        altitude: fix.altitude, at: fix.at) ?? false
        // Ручная запись «жива», пока едет машина: пешком (медленнее 10 км/ч) — не считается (B7).
        // Если адаптер на связи, концом поездки служит остановка двигателя.
        let carMoving = fix.speed >= 0 ? fix.speed * 3.6 >= TripDraft.gpsMovingCarKmh : moving
        if carMoving, draft?.manual == true, draft?.engineFirstAt == nil { draft?.lastAlive = fix.at }
        // Автоматическая: адаптер молчит, а GPS видит езду — поездка продолжается (B4).
        if draft?.manual == false, adapterSilent(at: fix.at), fix.speed * 3.6 >= TripDraft.gpsDrivingKmh {
            draft?.lastAlive = fix.at
        }
        return draft?.manual == true ? saveIfDue(at: fix.at) : []
    }

    /// Проверка по времени: не пора ли закрыть поездку, которую никто не продолжает.
    mutating func tick(at now: Date) -> [Effect] {
        let silent = adapterSilent(at: now)
        guard draft?.manual != true, let last = draft?.lastAlive, !engineAlive || silent,
              now.timeIntervalSince(last) > config.stopTimeout else { return [] }
        return finish(silent ? .adapterSilent : .engineOff)
    }

    /// «Начать поездку» вручную — по GPS, без адаптера.
    mutating func startManual(at now: Date) -> [Effect] {
        guard draft == nil else { return [] }
        return begin(at: now, manual: true)
    }

    /// «Закончить» — ручную или автоматическую запись.
    mutating func stop(at now: Date) -> [Effect] {
        guard draft != nil else { return [] }
        // Двигатель ещё работает — поездка до нажатия; заглушён — до его остановки, а не до нажатия (B7).
        if engineAlive, !adapterSilent(at: now) { draft?.lastAlive = now }
        return finish(.manualStop)
    }

    /// После перезапуска приложения: черновик с диска либо продолжается, либо закрывается.
    mutating func resume(_ saved: TripDraft, at now: Date) -> [Effect] {
        guard draft == nil else { return [] }
        let limit = saved.manual ? config.manualResumeLimit : config.stopTimeout
        if now.timeIntervalSince(saved.lastAlive) > limit {
            var closed = saved
        closed.upgradeLegacy()
        closed.close()
        return [.finished(closed, .recovered)]
        }
        var resumed = saved
        resumed.upgradeLegacy()
        // Пока приложение не работало, скорость не писалась — пробел закроет GPS.
        resumed.lastSampleAt = nil
        resumed.lastSpeed = nil
        draft = resumed
        lastSave = now
        return []
    }

    /// Дописать в текущую поездку то, что пришло позже (например, одометр в начале).
    mutating func update(_ change: (inout TripDraft) -> Void) {
        guard var current = draft else { return }
        change(&current)
        draft = current
    }

    // MARK: - Топливо

    /// Сколько литров списать из расчётного остатка в баке с прошлого вызова (с поправочным коэффициентом).
    ///
    /// Сколько уже списано, хранится в самом черновике (`fuelDeducted`) и переживает перезапуск приложения (B5).
    /// Для черновика версии 1.7 это неизвестно — считаем, что списано всё, что накоплено к моменту перезапуска.
    mutating func takeBurnedFuel(correction: Double) -> Double {
        guard var current = draft, current.hasFuel else { return 0 }
        let liters = current.fuelLiters * correction
        let done = current.fuelDeducted ?? liters
        current.fuelDeducted = max(done, liters)
        draft = current
        return max(0, liters - done)
    }

    // MARK: - Внутреннее

    private mutating func begin(at now: Date, manual: Bool) -> [Effect] {
        var fresh = TripDraft(start: now, lastAlive: now)
        fresh.manual = manual
        draft = fresh
        lastSave = now
        return [.began(manual: manual), .saveDraft]
    }

    private mutating func saveIfDue(at now: Date) -> [Effect] {
        guard now.timeIntervalSince(lastSave) > config.draftSaveInterval else { return [] }
        lastSave = now
        return [.saveDraft]
    }

    /// Адаптер молчит: связи нет или ответов не было дольше `silenceAfter`.
    func adapterSilent(at now: Date) -> Bool {
        guard linkUp, let lastReadingAt else { return true }
        return now.timeIntervalSince(lastReadingAt) > Self.silenceAfter
    }

    private mutating func finish(_ reason: TripEndReason) -> [Effect] {
        guard var finished = draft else { return [] }
        finished.close()
        draft = nil
        engineAlive = false
        return [.finished(finished, reason)]
    }
}
