import Foundation
import CoreLocation
import SwiftData
import UserNotifications

/// Настройки журнала пробегов.
enum CarPrefs {
    static let enabled = "car.enabled"
    /// Сколько секунд без работающего двигателя или без связи считать концом поездки.
    static let stopTimeout = "car.stopTimeoutSec"
    /// Поездки короче этого в журнал не попадают, м.
    static let minTripMeters = "car.minTripMeters"
    static let readCoolant = "car.read.coolant"
    static let readFuel = "car.read.maf"
    static let readFuelLevel = "car.read.fuelLevel"
    static let notify = "car.notify"
    /// Поправка к оценке расхода топлива (по заправкам).
    static let fuelFactor = "car.fuelFactor"
    /// Каким запросом читается одометр машины; пусто — не читается.
    static let odometerQuery = "car.odometerQuery"
    /// Ручной одометр: показание, дата ввода и поправочный коэффициент.
    static let odoBaseKm = "car.odoBaseKm"
    static let odoBaseDate = "car.odoBaseDate"
    static let odoFactor = "car.odoFactor"
    /// Протокол шины машины, который нашёл адаптер (номер для команды ATSP). С ним адаптер
    /// не ищет протокол заново при выключенном зажигании и отвечает быстро.
    static let busProtocol = "car.busProtocol"
    /// Цена топлива за литр — для стоимости поездки.
    static let fuelPrice = "car.fuelPrice"
    /// Расчётный остаток топлива в баке, л: вводится после заправки и убывает по оценке расхода.
    static let tankLiters = "car.tankLiters"
    /// Предупреждать, если машина едет, а адаптер не на связи (не проснулся).
    static let warnNoAdapter = "car.warnNoAdapter"

    static let defaultStopTimeout = 180
    static let defaultMinTripMeters = 200

    private static var defaults: UserDefaults { .standard }

    static var isEnabled: Bool { defaults.bool(forKey: enabled) }
    static var stopTimeoutSeconds: TimeInterval {
        let stored = defaults.integer(forKey: stopTimeout)
        return TimeInterval(stored > 0 ? stored : defaultStopTimeout)
    }
    static var minTripKm: Double {
        let stored = defaults.object(forKey: minTripMeters) == nil ? defaultMinTripMeters : defaults.integer(forKey: minTripMeters)
        return Double(stored) / 1000
    }
    /// Переключатель, включённый по умолчанию.
    static func flag(_ key: String) -> Bool { defaults.object(forKey: key) as? Bool ?? true }
    static var fuelCorrection: Double {
        let stored = defaults.double(forKey: fuelFactor)
        return stored > 0 ? stored : 1
    }
    static var selectedOdometerQuery: OdometerQuery? {
        let id = defaults.string(forKey: odometerQuery) ?? ""
        return OdometerQuery.all.first { $0.id == id }
    }
}

/// Фирменный запрос одометра Toyota: какому блоку, что спросить и как разобрать ответ.
/// Источник — открытая база OBDb (Toyota-Corolla). Для машин до 2019 года запросы не подтверждены,
/// поэтому приложение их только пробует, а включает чтение одометра сам владелец, сверив число с приборкой.
struct OdometerQuery: Identifiable, Hashable {
    let id: String
    /// Адрес блока и адрес его ответа на шине CAN.
    let header: String
    let receive: String
    let command: String
    let title: String

    func decode(_ response: String) -> Double? {
        let value = command == "2128" ? OBDMath.odometerLocal(response) : OBDMath.odometerUDS(response)
        // Правдоподобное показание: от 100 км до 2 млн км.
        guard let value, value >= 100, value <= 2_000_000 else { return nil }
        return value
    }

    static let all: [OdometerQuery] = [
        OdometerQuery(id: "7C0-220103", header: "7C0", receive: "7C8", command: "220103", title: "Приборная панель (7C0)"),
        OdometerQuery(id: "700-220103", header: "700", receive: "708", command: "220103", title: "Блок двигателя (700)"),
        OdometerQuery(id: "701-220103", header: "701", receive: "709", command: "220103", title: "Блок 701"),
        OdometerQuery(id: "7E0-2128", header: "7E0", receive: "7E8", command: "2128", title: "Блок двигателя (7E0, запрос 21 28)"),
    ]
}

struct OdometerProbeResult: Identifiable {
    let query: OdometerQuery
    var km: Double?
    /// Что ответил адаптер.
    var raw: String
    var id: String { query.id }
}

/// Ручной одометр: показание с приборки, введённое владельцем, плюс пробег поездок после него.
enum CarOdometer {
    private static var defaults: UserDefaults { .standard }

    static var baseKm: Double { defaults.double(forKey: CarPrefs.odoBaseKm) }
    static var baseDate: Date { Date(timeIntervalSince1970: defaults.double(forKey: CarPrefs.odoBaseDate)) }
    static var factor: Double {
        let stored = defaults.double(forKey: CarPrefs.odoFactor)
        return stored > 0 ? stored : 1
    }

    /// Расчётное показание одометра сейчас; nil — показание ещё не вводили.
    static func current(trips: [CarTrip]) -> Double? {
        guard baseKm > 0 else { return nil }
        return baseKm + distanceSinceBase(trips) * factor
    }

    static func distanceSinceBase(_ trips: [CarTrip]) -> Double {
        let since = baseDate
        return trips.filter { $0.start > since }.reduce(0) { $0 + $1.distanceKm }
    }

    /// Сверка с приборкой: запоминает реальное показание и, если с прошлой сверки набралось
    /// хотя бы 50 км по журналу, уточняет поправочный коэффициент (в пределах ±10 %).
    static func check(realKm: Double, trips: [CarTrip]) {
        let logged = distanceSinceBase(trips)
        if baseKm > 0, logged >= 50, realKm > baseKm {
            let fresh = (realKm - baseKm) / logged
            defaults.set(min(max(fresh, 0.9), 1.1), forKey: CarPrefs.odoFactor)
        }
        defaults.set(realKm, forKey: CarPrefs.odoBaseKm)
        defaults.set(Date().timeIntervalSince1970, forKey: CarPrefs.odoBaseDate)
    }
}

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

/// Журнал пробегов: слушает адаптер OBD2, сам начинает и заканчивает поездку, пишет скорость и трек GPS.
///
/// Начало поездки — адаптер на связи и двигатель работает; конец — двигатель не работает или связи нет
/// дольше заданного времени. Всё происходит на главном потоке.
final class CarTripService: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = CarTripService()

    @Published private(set) var status = "Журнал пробегов выключен"
    @Published private(set) var isRecording = false
    @Published private(set) var liveSpeed: Double?
    @Published private(set) var liveRPM: Double?
    @Published private(set) var liveCoolant: Double?
    /// Расчётная нагрузка двигателя, %.
    @Published private(set) var liveLoad: Double?
    /// Напряжение бортовой сети, В.
    @Published private(set) var liveVoltage: Double?
    /// Сколько литров этой поездки уже вычтено из расчётного остатка в баке.
    private var fuelSeen = 0.0
    @Published private(set) var liveFuelLevel: Double?
    @Published private(set) var liveDistanceKm = 0.0
    @Published private(set) var liveFuelLiters: Double?
    @Published private(set) var liveStart: Date?
    /// Параметры, которые отдаёт машина (номера PID); пусто — ещё не спрашивали.
    @Published private(set) var supported: Set<Int> = []
    @Published private(set) var odometerProbe: [OdometerProbeResult] = []
    @Published private(set) var isProbingOdometer = false
    @Published private(set) var locationAccess = ""
    /// Запись начата вручную по GPS.
    @Published private(set) var isManual = false
    /// Текущая поездка без дребезга — для карты на экране приборов.
    @Published private(set) var liveTrack: [TripPoint] = []
    /// Мгновенный расход топлива, л/ч (оценка).
    @Published private(set) var liveFuelRate: Double?
    // Данные GPS для экрана приборов
    @Published private(set) var liveGPSSpeed: Double?
    @Published private(set) var liveAccuracy: Double?
    @Published private(set) var liveAltitude: Double?
    @Published private(set) var liveCourse: Double?
    @Published private(set) var liveCoordinate: CLLocationCoordinate2D?

    private let link = OBDLink.shared
    private var draft: TripDraft?
    private var pollToken = 0
    private var cycleIndex = 0
    private var engineAlive = false
    /// Шина машины — CAN с 11-битными адресами (только на ней пробуем запросы одометра).
    private var canBus = false
    private var lastDraftSave = Date.distantPast
    /// Когда опрос адаптера последний раз подавал признаки жизни.
    private var lastActivity = Date.distantPast
    private var geocoders: [CLGeocoder] = []
    /// Открыт экран приборов — GPS работает и без записи поездки.
    private var monitorCount = 0
    private var lastTrackPublish = Date.distantPast
    /// Для экрана разработчика Lab: циклы опроса адаптера (не @Published — экран обновляет их сам по таймеру).
    private(set) var pollCycles = 0
    private(set) var lastPollDuration: TimeInterval?
    private(set) var lastPollAt: Date?

    private lazy var locationManager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        // Точки каждую секунду: по доплеровской скорости фильтр понимает, что машина стоит.
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        return manager
    }()

    // MARK: - Включение

    /// Вызывается при запуске приложения и при изменении настроек.
    func activate() {
        // Демо-режим Lab: ни адаптера, ни фонового GPS.
        if AppVariant.isDemo {
            pollToken += 1
            link.deactivate()
            status = "Демо-режим: адаптер и фоновый GPS выключены"
            return
        }
        guard CarPrefs.isEnabled, OBDLink.savedAdapterID != nil else {
            pollToken += 1
            link.deactivate()
            status = CarPrefs.isEnabled ? "Адаптер не сопряжён" : "Журнал пробегов выключен"
            return
        }
        link.onReady = { [weak self] in self?.linkReady() }
        link.onDisconnect = { [weak self] in self?.linkLost() }
        recoverDraft()
        if link.state == .off || link.state == .waiting {
            status = "Жду адаптер — заведите машину"
        }
        link.activate()
        refreshLocationAccess()
        pruneOldSamples()
        startDriveWatch()
    }

    /// Подтолкнуть журнал: включить связь и, если опрос адаптера заглох (система усыпляла приложение),
    /// запустить его заново. Вызывается при открытии приложения и командой «Начать поездку».
    func wake() {
        activate()
        restartPollingIfStalled()
    }

    private func restartPollingIfStalled() {
        guard link.isReady, Date().timeIntervalSince(lastActivity) > 20 else { return }
        linkReady()
    }

    private func linkReady() {
        pollToken += 1
        cycleIndex = 0
        lastActivity = Date()
        status = "Адаптер на связи"
        if let known = UserDefaults.standard.string(forKey: CarPrefs.busProtocol), !known.isEmpty {
            link.send("ATSP" + known) { _ in }
        }
        bootstrap(pollToken)
    }

    private func linkLost() {
        pollToken += 1
        engineAlive = false
        liveSpeed = nil
        liveRPM = nil
        if draft != nil {
            status = "Связь с адаптером пропала — жду"
            saveDraft()
            scheduleStaleCheck()
        } else {
            status = "Жду адаптер — заведите машину"
        }
    }

    /// Узнаём, какие параметры отдаёт машина. Пока зажигание выключено, блок двигателя молчит — повторяем.
    private func bootstrap(_ token: Int) {
        guard token == pollToken, link.isReady else { return }
        let knowsProtocol = !(UserDefaults.standard.string(forKey: CarPrefs.busProtocol) ?? "").isEmpty
        link.send("0100", timeout: knowsProtocol ? 5 : 12) { [weak self] response in
            guard let self, token == self.pollToken else { return }
            self.lastActivity = Date()
            let pids = response.map { OBDMath.supported($0, base: 0) } ?? []
            guard !pids.isEmpty else {
                self.status = "Адаптер на связи, зажигание выключено"
                self.finishIfStale()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in self?.bootstrap(token) }
                return
            }
            self.supported = pids
            let detectBus = { [weak self] in
                guard let self else { return }
                self.link.send("ATDPN") { [weak self] answer in
                    guard let self, token == self.pollToken else { return }
                    // Ответ вида «A6»: буква A — протокол найден автоматически, цифра — его номер.
                    var code = answer.map(OBDMath.clean) ?? ""
                    if code.count == 2, code.hasPrefix("A") { code.removeFirst() }
                    self.canBus = code == "6" || code == "8"
                    if code.count == 1, "123456789ABC".contains(code) {
                        UserDefaults.standard.set(code, forKey: CarPrefs.busProtocol)
                        self.link.send("ATSP" + code) { _ in }
                    }
                    self.cycle(token)
                }
            }
            if pids.contains(0x20) {
                self.link.send("0120") { [weak self] more in
                    guard let self, token == self.pollToken else { return }
                    if let more { self.supported.formUnion(OBDMath.supported(more, base: 0x20)) }
                    detectBus()
                }
            } else {
                detectBus()
            }
        }
    }

    // MARK: - Опрос

    private struct Reading {
        var rpm: Double?
        var speed: Double?
        var maf: Double?
        var coolant: Double?
        var fuelLevel: Double?
        var load: Double?
        var voltage: Double?
    }

    private func supports(_ pid: Int) -> Bool { supported.isEmpty || supported.contains(pid) }

    private func cycle(_ token: Int) {
        guard token == pollToken, link.isReady else { return }
        cycleIndex += 1
        var commands = ["010C", "010D"]
        if CarPrefs.flag(CarPrefs.readFuel), supports(0x10) { commands.append("0110") }
        // Нагрузка меняется быстро — через цикл; напряжение и температура — редко.
        if cycleIndex % 2 == 0, supports(0x04) { commands.append("0104") }
        if cycleIndex % 10 == 1 { commands.append("ATRV") }
        if cycleIndex % 30 == 1 {
            if CarPrefs.flag(CarPrefs.readCoolant), supports(0x05) { commands.append("0105") }
            if CarPrefs.flag(CarPrefs.readFuelLevel), supports(0x2F) { commands.append("012F") }
        }
        run(commands, index: 0, reading: Reading(), started: Date(), token: token)
    }

    /// Команды цикла идут по одной: если блок двигателя не ответил на первую, остальные не шлём.
    private func run(_ commands: [String], index: Int, reading: Reading, started: Date, token: Int) {
        guard token == pollToken else { return }
        guard index < commands.count else {
            finishCycle(reading, started: started, token: token)
            return
        }
        let command = commands[index]
        // Когда двигатель молчит, адаптер долго ищет протокол — даём ему договорить.
        let timeout: TimeInterval = index == 0 && !engineAlive ? 5 : 2
        link.send(command, timeout: timeout) { [weak self] response in
            guard let self, token == self.pollToken else { return }
            var reading = reading
            if let response {
                switch command {
                case "010C": reading.rpm = OBDMath.rpm(response)
                case "010D": reading.speed = OBDMath.speed(response)
                case "0110": reading.maf = OBDMath.maf(response)
                case "0104": reading.load = OBDMath.load(response)
                case "ATRV": reading.voltage = OBDMath.voltage(response)
                case "0105": reading.coolant = OBDMath.coolant(response)
                case "012F": reading.fuelLevel = OBDMath.fuelLevel(response)
                default: break
                }
            }
            if index == 0, reading.rpm == nil {
                self.finishCycle(reading, started: started, token: token)
            } else {
                self.run(commands, index: index + 1, reading: reading, started: started, token: token)
            }
        }
    }

    private func finishCycle(_ reading: Reading, started: Date, token: Int) {
        lastActivity = Date()
        pollCycles += 1
        lastPollDuration = Date().timeIntervalSince(started)
        lastPollAt = Date()
        consume(reading, at: Date())
        // В фоне система даёт приложению около 10 секунд после каждого ответа адаптера,
        // поэтому пауза между опросами короткая даже при заглушённом двигателе.
        let period = engineAlive ? 1.0 : 3.0
        let delay = max(0.15, period - Date().timeIntervalSince(started))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.cycle(token) }
    }

    private func consume(_ reading: Reading, at now: Date) {
        liveRPM = reading.rpm
        liveSpeed = reading.speed
        liveFuelRate = reading.maf.map { OBDMath.fuelRate(mafGramsPerSecond: $0) * 3600 * CarPrefs.fuelCorrection }
        if let coolant = reading.coolant { liveCoolant = coolant }
        if let level = reading.fuelLevel { liveFuelLevel = level }
        if let load = reading.load { liveLoad = load }
        if let voltage = reading.voltage { liveVoltage = voltage }

        let alive = (reading.rpm ?? 0) > 0 || (reading.speed ?? 0) > 0
        engineAlive = alive
        if alive {
            if draft == nil { beginTrip(at: now) }
            draft?.lastAlive = now
        }
        guard draft != nil else {
            status = reading.rpm == nil ? "Адаптер на связи, зажигание выключено" : "Адаптер на связи, двигатель не работает"
            return
        }
        if let speed = reading.speed {
            draft?.addSample(speed: speed, maf: reading.maf, rpm: reading.rpm, at: now)
        }
        if let coolant = reading.coolant { draft?.coolant = coolant }
        if let level = reading.fuelLevel {
            if draft?.fuelLevelStart == nil { draft?.fuelLevelStart = level }
            draft?.fuelLevelEnd = level
        }
        publishDraft()
        if draft?.manual == true {
            status = "Запись по GPS (адаптер на связи)"
        } else {
            status = alive ? "Идёт запись поездки" : "Двигатель заглушён — жду продолжения"
        }
        if now.timeIntervalSince(lastDraftSave) > 30 { saveDraft() }
        if !alive, draft?.manual != true, let last = draft?.lastAlive, now.timeIntervalSince(last) > CarPrefs.stopTimeoutSeconds {
            finishTrip()
        }
    }

    private func publishDraft() {
        guard let draft else { return }
        liveDistanceKm = draft.distanceKm
        liveFuelLiters = draft.hasFuel ? draft.fuelLiters * CarPrefs.fuelCorrection : nil
        // Расчётный остаток в баке убывает на израсходованное с прошлого обновления.
        if let liters = liveFuelLiters {
            let burned = liters - fuelSeen
            let defaults = UserDefaults.standard
            let tank = defaults.double(forKey: CarPrefs.tankLiters)
            if burned > 0, burned < 2, tank > 0 {
                defaults.set(max(0, tank - burned), forKey: CarPrefs.tankLiters)
            }
            fuelSeen = liters
        }
        liveStart = draft.start
        // Карту обновляем не чаще раза в 3 с: очистка трека на длинной поездке не бесплатная.
        if Date().timeIntervalSince(lastTrackPublish) >= 3 {
            lastTrackPublish = Date()
            liveTrack = TrackCleaner.clean(draft.track)
        }
    }

    // MARK: - Поездка

    private func beginTrip(at now: Date, manual: Bool = false) {
        var fresh = TripDraft(start: now, lastAlive: now)
        fuelSeen = 0
        fresh.manual = manual
        draft = fresh
        isRecording = true
        isManual = manual
        liveStart = now
        liveDistanceKm = 0
        liveFuelLiters = nil
        liveTrack = []
        lastTrackPublish = .distantPast
        startLocation()
        saveDraft()
        if let query = CarPrefs.selectedOdometerQuery, canBus {
            readOdometer(query) { [weak self] km, _ in
                if let km { self?.draft?.odoStart = km }
            }
        }
    }

    private func finishTrip() {
        guard let finished = draft else { return }
        draft = nil
        isRecording = false
        isManual = false
        liveStart = nil
        liveTrack = []
        if monitorCount == 0 { stopLocation() }
        removeDraftFile()
        status = link.isReady ? "Адаптер на связи, двигатель не работает" : "Жду адаптер — заведите машину"
        if let query = CarPrefs.selectedOdometerQuery, canBus, link.isReady {
            readOdometer(query) { [weak self] km, _ in self?.store(finished, odoEnd: km) }
        } else {
            store(finished, odoEnd: nil)
        }
    }

    /// Поездка без связи и без работающего двигателя дольше положенного — закрываем.
    private func finishIfStale() {
        guard draft?.manual != true, let last = draft?.lastAlive, !engineAlive,
              Date().timeIntervalSince(last) > CarPrefs.stopTimeoutSeconds else { return }
        finishTrip()
    }

    // MARK: - Парковка

    /// Запомнить, что машина оставлена в текущей точке (кнопка «Я припарковался здесь»).
    func saveParkingHere() {
        guard let coordinate = liveCoordinate else { return }
        parkHere(lat: coordinate.latitude, lon: coordinate.longitude, automatic: false, date: Date())
    }

    /// Новое место парковки; старые храним только последние 20.
    private func parkHere(lat: Double, lon: Double, automatic: Bool, date: Date) {
        let uid = UUID().uuidString
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            let spot = ParkingSpot(lat: lat, lon: lon, automatic: automatic, date: date)
            spot.uid = uid
            context.insert(spot)
            let all = (try? context.fetch(FetchDescriptor<ParkingSpot>(sortBy: [SortDescriptor(\.date, order: .reverse)]))) ?? []
            for old in all.dropFirst(20) { context.delete(old) }
            try? context.save()
        }
        resolvePlace(TripPoint(t: 0, lat: lat, lon: lon)) { name in
            Task { @MainActor in
                let context = MainStore.shared.container.mainContext
                let descriptor = FetchDescriptor<ParkingSpot>(predicate: #Predicate { $0.uid == uid })
                guard let spot = (try? context.fetch(descriptor))?.first else { return }
                spot.address = name
                try? context.save()
            }
        }
    }

    // MARK: - Ручная запись

    /// Начать запись поездки вручную — по GPS, без адаптера (если адаптер на связи, его данные тоже пишутся).
    func startManualTrip() {
        guard draft == nil else { return }
        guard !AppVariant.isDemo else {
            status = "Демо-режим: запись поездок выключена"
            return
        }
        beginTrip(at: Date(), manual: true)
        status = "Запись по GPS"
    }

    /// Закончить текущую запись (ручную или автоматическую) прямо сейчас.
    func stopTrip() {
        guard draft != nil else { return }
        draft?.lastAlive = Date()
        finishTrip()
    }

    // MARK: - Экран приборов

    /// Экран приборов открыт: GPS нужен и без записи поездки.
    func startMonitoring() {
        monitorCount += 1
        refreshLocationAccess()
        startLocation()
    }

    func stopMonitoring() {
        monitorCount = max(0, monitorCount - 1)
        if monitorCount == 0, draft == nil { stopLocation() }
    }

    private func scheduleStaleCheck() {
        let delay = CarPrefs.stopTimeoutSeconds + 2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.finishIfStale() }
    }

    private func store(_ finished: TripDraft, odoEnd: Double?) {
        guard max(finished.distanceObd, finished.distanceGps) >= CarPrefs.minTripKm else { return }
        let track = Self.thin(finished.track, limit: 3000)
        let speeds = Self.thin(finished.speeds, limit: 1200)
        let samples = Self.thin(finished.samples, limit: 3600)
        let gpsOnly = !finished.hasObdSpeed
        let uid = UUID().uuidString
        let correction = CarPrefs.fuelCorrection
        let wantsNotice = CarPrefs.flag(CarPrefs.notify)
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            let trip = CarTrip(start: finished.start, end: finished.lastAlive)
            trip.uid = uid
            trip.distanceObdKm = finished.hasObdSpeed ? finished.distanceObd : 0
            trip.distanceGpsKm = finished.distanceGps
            trip.fuelLiters = finished.hasFuel ? finished.fuelLiters : nil
            trip.maxSpeed = finished.maxSpeed
            trip.odoStartKm = finished.odoStart
            trip.odoEndKm = odoEnd
            trip.coolantC = finished.coolant
            trip.fuelLevelStart = finished.fuelLevelStart
            trip.fuelLevelEnd = finished.fuelLevelEnd
            trip.track = track
            trip.speeds = speeds
            trip.samples = samples
            trip.gpsOnly = gpsOnly
            context.insert(trip)
            try? context.save()
            if wantsNotice {
                Self.notify(km: trip.distanceKm, duration: trip.duration, liters: trip.fuel(factor: correction), uid: uid)
            }
        }
        // Конец поездки — место парковки.
        if let last = finished.track.last {
            parkHere(lat: last.lat, lon: last.lon, automatic: true, date: finished.lastAlive)
        }
        resolvePlace(track.first) { name in Self.update(uid: uid) { $0.startPlace = name } }
        resolvePlace(track.last) { name in Self.update(uid: uid) { $0.endPlace = name } }
    }

    /// Прореживает длинный ряд до заданного числа точек, сохраняя первую и последнюю.
    static func thin<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit, limit > 2 else { return items }
        let step = Double(items.count - 1) / Double(limit - 1)
        return (0..<limit).map { items[min(items.count - 1, Int((Double($0) * step).rounded()))] }
    }

    private static func update(uid: String, _ change: @escaping (CarTrip) -> Void) {
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            let descriptor = FetchDescriptor<CarTrip>(predicate: #Predicate { $0.uid == uid })
            guard let trip = (try? context.fetch(descriptor))?.first else { return }
            change(trip)
            try? context.save()
        }
    }

    private func resolvePlace(_ point: TripPoint?, done: @escaping (String) -> Void) {
        guard let point else { return }
        let geocoder = CLGeocoder()
        geocoders.append(geocoder)
        let location = CLLocation(latitude: point.lat, longitude: point.lon)
        geocoder.reverseGeocodeLocation(location) { [weak self] placemarks, _ in
            DispatchQueue.main.async {
                self?.geocoders.removeAll { $0 === geocoder }
                guard let mark = placemarks?.first else { return }
                let street = [mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.joined(separator: " ")
                let first = street.isEmpty ? (mark.name ?? "") : street
                let name = [first, mark.locality ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
                if !name.isEmpty { done(name) }
            }
        }
    }

    private static func notify(km: Double, duration: TimeInterval, liters: Double?, uid: String) {
        guard !AppVariant.isDemo else { return }
        let content = UNMutableNotificationContent()
        content.title = "Поездка записана"
        var parts = ["\(km.formatted(.number.precision(.fractionLength(1)))) км", "\(Int((duration / 60).rounded())) мин"]
        if let liters { parts.append("≈\(liters.formatted(.number.precision(.fractionLength(1)))) л") }
        content.body = parts.joined(separator: " · ")
        // Без звука: уведомление тихое.
        let request = UNNotificationRequest(identifier: "car.trip.\(uid)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    // MARK: - Черновик поездки на диске

    private static var draftURL: URL? {
        guard let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(AppVariant.draftFileName)
    }

    /// Есть ли на диске черновик незаконченной поездки и сколько он весит — для экрана разработчика Lab.
    static var draftFileBytes: Int? {
        guard let url = draftURL,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else { return nil }
        return size.intValue
    }

    private func saveDraft() {
        guard let draft, let url = Self.draftURL, let data = try? JSONEncoder().encode(draft) else { return }
        try? data.write(to: url, options: .atomic)
        lastDraftSave = Date()
    }

    private func removeDraftFile() {
        guard let url = Self.draftURL else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// После перезапуска приложения: незаконченная поездка либо продолжается, либо закрывается.
    private func recoverDraft() {
        guard draft == nil, let url = Self.draftURL, let data = try? Data(contentsOf: url),
              var saved = try? JSONDecoder().decode(TripDraft.self, from: data) else { return }
        // Ручная запись ждёт дольше: её заканчивает владелец.
        let limit = saved.manual ? 1800 : CarPrefs.stopTimeoutSeconds
        if Date().timeIntervalSince(saved.lastAlive) > limit {
            removeDraftFile()
            store(saved, odoEnd: nil)
            return
        }
        // Пока приложение не работало, скорость не писалась — пробел закроет GPS.
        saved.lastSampleAt = nil
        saved.lastSpeed = nil
        draft = saved
        isRecording = true
        isManual = saved.manual
        publishDraft()
        startLocation()
        scheduleStaleCheck()
    }

    // MARK: - Одометр

    /// Спросить одометр у блока машины. Возвращает километры и сырой ответ адаптера.
    private func readOdometer(_ query: OdometerQuery, done: @escaping (Double?, String) -> Void) {
        let commands = ["ATSH" + query.header, "ATCRA" + query.receive, query.command, "ATAR", "ATSH7DF"]
        link.sendSequence(commands, timeout: 3) { responses in
            let answer: String? = responses.count > 2 ? responses[2] : nil
            let raw = answer.map(OBDMath.clean) ?? ""
            done(answer.flatMap(query.decode), raw.isEmpty ? "нет ответа" : raw.replacingOccurrences(of: "\n", with: " "))
        }
    }

    /// Проба всех известных запросов одометра (кнопка в настройках). Нужны включённое зажигание и связь.
    func probeOdometer() {
        guard link.isReady, !isProbingOdometer else { return }
        guard canBus else {
            odometerProbe = OdometerQuery.all.map {
                OdometerProbeResult(query: $0, km: nil, raw: "шина машины не CAN — запрос не отправлялся")
            }
            return
        }
        isProbingOdometer = true
        odometerProbe = []
        probeNext(0)
    }

    private func probeNext(_ index: Int) {
        guard index < OdometerQuery.all.count, link.isReady else {
            isProbingOdometer = false
            return
        }
        let query = OdometerQuery.all[index]
        readOdometer(query) { [weak self] km, raw in
            self?.odometerProbe.append(OdometerProbeResult(query: query, km: km, raw: raw))
            self?.probeNext(index + 1)
        }
    }

    /// Произвольная команда адаптеру — для консоли в настройках.
    func console(_ command: String, done: @escaping (String) -> Void) {
        guard link.isReady else {
            done("нет связи с адаптером")
            return
        }
        link.send(command, timeout: 8) { response in
            let text = response.map(OBDMath.clean) ?? ""
            done(text.isEmpty ? "нет ответа" : text)
        }
    }

    // MARK: - Сон и пробуждение адаптера

    /// Чип адаптера: от него зависит, можно ли настроить пробуждение при пуске двигателя.
    enum AdapterChip: Equatable {
        /// Чип STN (OBDLink, часть vLinker): сон и пробуждение по напряжению настраиваются.
        case stn(String)
        /// Настоящий ELM327 v2.x: сон настраивается программируемыми параметрами.
        case elm2(String)
        /// Копия ELM327 (обычно «v1.5»): сном управляет отдельный контроллер, командами не настроить.
        case clone(String)
        case unknown
    }

    struct WakeReport {
        var chip: AdapterChip = .unknown
        /// Напряжение бортсети сейчас, В.
        var voltage: Double?
        /// Ответы адаптера, по строке на команду.
        var lines: [String] = []
    }

    @Published private(set) var wakeReport: WakeReport?
    @Published private(set) var isConfiguringWake = false
    /// Засыпание адаптера, как его показала последняя проверка: true — может засыпать, false — сон запрещён,
    /// nil — не проверено или чип не позволяет.
    @Published private(set) var adapterSleeps: Bool?

    /// Определить чип адаптера и напряжение бортсети.
    func identifyAdapter() {
        guard link.isReady, !isConfiguringWake else { return }
        isConfiguringWake = true
        let commands = ["ATI", "AT@1", "STI", "STDI", "ATRV", "ATPPS"]
        link.sendSequence(commands, timeout: 3) { [weak self] responses in
            guard let self else { return }
            var report = WakeReport()
            let texts = responses.map { ($0.map(OBDMath.clean) ?? "").replacingOccurrences(of: "\n", with: " ") }
            for (command, text) in zip(commands, texts) where command != "ATPPS" {
                report.lines.append("\(command) → \(text.isEmpty ? "нет ответа" : text)")
            }
            let ati = texts[0], sti = texts[2]
            if sti.contains("STN") {
                report.chip = .stn(sti)
            } else if let range = ati.range(of: "V2.") {
                report.chip = .elm2(String(ati[range.lowerBound...]))
            } else if ati.contains("ELM") {
                report.chip = .clone(ati)
            }
            let volts = texts[4].replacingOccurrences(of: "V", with: "")
            report.voltage = Double(volts)
            if case .elm2 = report.chip { self.adapterSleeps = Self.sleepsAllowed(texts[5]) }
            self.wakeReport = report
            self.isConfiguringWake = false
        }
    }

    /// Разобрать таблицу ATPPS: параметр 0E (управление питанием ELM327 v2).
    /// «0E:7AN» — наше значение включено: сон запрещён. Иначе действует заводское — может засыпать.
    private static func sleepsAllowed(_ table: String) -> Bool? {
        let flat = table.replacingOccurrences(of: " ", with: "").uppercased()
        guard let range = flat.range(of: "0E:") else { return nil }
        let entry = flat[range.upperBound...].prefix(3)
        guard entry.count == 3 else { return nil }
        return !(entry.hasPrefix("7A") && entry.hasSuffix("N"))
    }

    /// Разрешить или запретить адаптеру (ELM327 v2) засыпать.
    ///
    /// Параметр 0E — управление питанием. Значение 7A — то же, что заводское 9A, но со снятым старшим битом
    /// «режимы пониженного питания включены»: адаптер не уходит в сон ни по молчанию, ни по зажиганию.
    /// Разрешить сон — вернуть заводское значение (ATPP 0E OFF). Вступает в силу после перезапуска адаптера.
    func setAdapterSleep(allowed: Bool) {
        guard link.isReady, !isConfiguringWake, case .elm2? = wakeReport?.chip else { return }
        isConfiguringWake = true
        let commands = allowed ? ["ATPP 0E OFF", "ATPPS"] : ["ATPP 0E SV 7A", "ATPP 0E ON", "ATPPS"]
        link.sendSequence(commands, timeout: 3) { [weak self] responses in
            guard let self else { return }
            var report = self.wakeReport ?? WakeReport()
            report.lines = zip(commands.dropLast(), responses).map { command, response in
                let text = (response.map(OBDMath.clean) ?? "").replacingOccurrences(of: "\n", with: " ")
                return "\(command) → \(text.isEmpty ? "нет ответа" : text)"
            }
            let refused = responses.dropLast().contains { ($0 ?? "").contains("?") || $0 == nil }
            let state = Self.sleepsAllowed(responses.last.flatMap { $0 } ?? "")
            self.adapterSleeps = state
            if refused || state != allowed {
                report.lines.append("Адаптер не принял настройку — его прошивка, видимо, управляет сном сама.")
            } else {
                report.lines.append(allowed
                    ? "Готово: адаптер снова может засыпать. Выключите и включите зажигание."
                    : "Готово: сон запрещён. Выключите и включите зажигание, чтобы настройка вступила в силу.")
            }
            self.wakeReport = report
            self.isConfiguringWake = false
        }
    }

    // MARK: - Машина едет, а адаптер молчит

    /// Когда машина начала ехать без адаптера; nil — не едет или адаптер на связи.
    private var drivingSince: Date?
    private var lastNoAdapterWarning = Date.distantPast
    /// Обычный GPS включён только ради этой проверки.
    private var watchingDrive = false

    /// Значительные перемещения будят приложение в фоне даже без адаптера: так видно, что машина поехала.
    private func startDriveWatch() {
        guard !AppVariant.isDemo, CarPrefs.flag(CarPrefs.warnNoAdapter), locationManager.authorizationStatus == .authorizedAlways,
              CLLocationManager.significantLocationChangeMonitoringAvailable() else { return }
        locationManager.startMonitoringSignificantLocationChanges()
    }

    private func checkDrivingWithoutAdapter(_ location: CLLocation) {
        guard CarPrefs.isEnabled, CarPrefs.flag(CarPrefs.warnNoAdapter), OBDLink.savedAdapterID != nil else { return }
        let speed = location.speed >= 0 ? location.speed * 3.6 : 0
        if link.isReady || speed < 15 {
            // Адаптер на связи или машина стоит: проверка не нужна.
            if link.isReady { drivingSince = nil }
            if link.isReady, watchingDrive { finishDriveWatch() }
            return
        }
        guard let since = drivingSince else {
            drivingSince = Date()
            // Значительное перемещение даёт одну точку — включаем обычный GPS, чтобы досмотреть.
            if draft == nil, monitorCount == 0, !watchingDrive {
                watchingDrive = true
                startLocation()
            }
            return
        }
        // Две минуты езды без адаптера: если бы он проснулся, телефон уже подключился бы.
        guard Date().timeIntervalSince(since) > 120, Date().timeIntervalSince(lastNoAdapterWarning) > 3600 else { return }
        lastNoAdapterWarning = Date()
        let content = UNMutableNotificationContent()
        content.title = "Адаптер не проснулся"
        content.body = "Машина едет уже пару минут, а сканер OBD2 не на связи — поездка пишется только по GPS. Нажмите кнопку на адаптере или проверьте, что он в разъёме."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "car.noAdapter", content: content, trigger: nil))
        status = "Машина едет, адаптер не на связи"
        finishDriveWatch()
    }

    private func finishDriveWatch() {
        guard watchingDrive else { return }
        watchingDrive = false
        if draft == nil, monitorCount == 0 { stopLocation() }
    }

    /// Чип STN: засыпать после остановки двигателя, просыпаться при пуске.
    ///
    /// Пуск двигателя поднимает напряжение бортсети с ~12,4–12,7 В до 13,5–14,4 В (заряжает генератор).
    /// Пробуждение: напряжение выше 13,2 В или скачок вверх на 0,2 В за секунду.
    /// Сон: напряжение ниже 13,0 В дольше 5 минут (двигатель заглушён). Сон по молчанию связи выключен,
    /// чтобы адаптер не засыпал посреди поездки. Порядок — как требует описание STN: сначала пробуждение,
    /// потом сон; затем проверка и перезапуск, чтобы настройки вступили в силу.
    func configureWakeOnEngine() {
        guard link.isReady, !isConfiguringWake, case .stn? = wakeReport?.chip else { return }
        isConfiguringWake = true
        let commands = [
            "STSLVLW >13.20, 1",
            "STSLVGW +0.20, 1000",
            "STSLVG on",
            "STSLVLS <13.00, 300",
            "STSLU off, on",
            "STSLVL on, on",
            "STSLCS",
        ]
        link.sendSequence(commands, timeout: 3) { [weak self] responses in
            guard let self else { return }
            var report = self.wakeReport ?? WakeReport()
            report.lines = zip(commands, responses).map { command, response in
                let text = (response.map(OBDMath.clean) ?? "").replacingOccurrences(of: "\n", with: " · ")
                return "\(command) → \(text.isEmpty ? "нет ответа" : text)"
            }
            let check = responses.last.flatMap { $0 } ?? ""
            if check.contains("!") {
                report.lines.append("В проверке есть «!» — какой-то порог не принят, пробуждение может не сработать.")
            } else {
                report.lines.append("Готово. Адаптер перезапускается, чтобы настройки вступили в силу.")
            }
            self.wakeReport = report
            self.isConfiguringWake = false
            // Перезапуск адаптера; связь восстановится сама.
            self.link.send("ATZ", timeout: 5) { _ in }
        }
    }

    // MARK: - GPS

    private func startLocation() {
        let access = locationManager.authorizationStatus
        guard access == .authorizedAlways || access == .authorizedWhenInUse else { return }
        // В демо-режиме Lab геопозиция только при открытом приложении.
        locationManager.allowsBackgroundLocationUpdates = !AppVariant.isDemo
        locationManager.showsBackgroundLocationIndicator = false
        locationManager.startUpdatingLocation()
    }

    private func stopLocation() {
        locationManager.stopUpdatingLocation()
    }

    /// Запрос доступа к геопозиции: сначала «при использовании», вторым нажатием — «всегда».
    func requestLocationAccess() {
        switch locationManager.authorizationStatus {
        case .notDetermined: locationManager.requestWhenInUseAuthorization()
        case .authorizedWhenInUse: locationManager.requestAlwaysAuthorization()
        default: break
        }
    }

    var hasAlwaysLocation: Bool { locationManager.authorizationStatus == .authorizedAlways }

    private func refreshLocationAccess() {
        switch locationManager.authorizationStatus {
        case .authorizedAlways: locationAccess = "Всегда"
        case .authorizedWhenInUse: locationAccess = "Только при открытом приложении"
        case .denied, .restricted: locationAccess = "Запрещена"
        default: locationAccess = "Не запрошена"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        refreshLocationAccess()
        startDriveWatch()
        if draft != nil || monitorCount > 0 { startLocation() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        if let latest = locations.last {
            liveGPSSpeed = latest.speed >= 0 ? latest.speed * 3.6 : nil
            liveAccuracy = latest.horizontalAccuracy >= 0 ? latest.horizontalAccuracy : nil
            liveAltitude = latest.verticalAccuracy >= 0 ? latest.altitude : nil
            liveCourse = latest.course >= 0 ? latest.course : nil
            if latest.horizontalAccuracy >= 0, latest.horizontalAccuracy <= 65 { liveCoordinate = latest.coordinate }
        }
        if let latest = locations.last { checkDrivingWithoutAdapter(latest) }
        guard draft != nil else { return }
        for location in locations {
            let moving = draft?.addLocation(lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                                            accuracy: location.horizontalAccuracy, gpsSpeed: location.speed,
                                            altitude: location.verticalAccuracy >= 0 ? location.altitude : nil,
                                            at: location.timestamp) ?? false
            // Ручная запись: «жива», пока машина движется.
            if moving, draft?.manual == true { draft?.lastAlive = location.timestamp }
        }
        // Адаптер молчит, а машина едет — пробег на экране идёт по GPS.
        if !engineAlive { publishDraft() }
        if draft?.manual == true, Date().timeIntervalSince(lastDraftSave) > 30 { saveDraft() }
        restartPollingIfStalled()
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    // MARK: - Хранение

    /// Посекундная скорость хранится 90 дней; итоги поездок и маршруты — без срока.
    private func pruneOldSamples() {
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            let cutoff = Date().addingTimeInterval(-90 * 86_400)
            let descriptor = FetchDescriptor<CarTrip>(predicate: #Predicate { $0.end < cutoff })
            let old = (try? context.fetch(descriptor)) ?? []
            var changed = false
            for trip in old where !trip.speedData.isEmpty || !trip.samplesData.isEmpty {
                trip.speedData = Data()
                trip.samplesData = Data()
                changed = true
            }
            if changed { try? context.save() }
        }
    }
}
