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
    /// Название машины на вкладке «Поездка».
    static let carName = "car.name"
    static let defaultCarName = "Toyota Corolla"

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
    /// Когда пришло каждое показание адаптера и скорость GPS — для свежести на экране (не @Published:
    /// экраны перечитывают раз в секунду).
    private(set) var liveStamps: [LiveParam: Date] = [:]
    private(set) var liveGPSAt: Date?
    /// Итог последней поездки — для состояния «Завершение» на вкладке «Поездка».
    @Published private(set) var lastSummary: TripSummary?

    /// Показания с отметками времени для экрана.
    var snapshot: LiveSnapshot {
        var values: [LiveParam: Double] = [:]
        values[.speed] = liveSpeed
        values[.rpm] = liveRPM
        values[.fuelRate] = liveFuelRate
        values[.coolant] = liveCoolant
        values[.fuelLevel] = liveFuelLevel
        values[.voltage] = liveVoltage
        values[.load] = liveLoad
        return LiveSnapshot(values: values, stamps: liveStamps, linkUp: screenshotLinkUp ?? link.isReady,
                            gpsSpeedKmh: liveGPSSpeed, gpsAt: liveGPSAt)
    }
    /// Только для снимков экрана Lab: «адаптер на связи» без адаптера.
    private var screenshotLinkUp: Bool?

    private let link = OBDLink.shared
    /// Жизненный цикл поездки (PulseCore): когда начать, когда закончить, что накопить.
    private var engine = TripEngine()
    private var draft: TripDraft? { engine.draft }
    private var pollToken = 0
    private var cycleIndex = 0
    private var engineAlive: Bool { engine.engineAlive }
    /// Шина машины — CAN с 11-битными адресами (только на ней пробуем запросы одометра).
    private var canBus = false
    private var lastDraftSave = Date.distantPast
    /// Когда опрос адаптера последний раз подавал признаки жизни.
    private var lastActivity = Date.distantPast
    private var geocoders: [CLGeocoder] = []
    /// Открыт экран приборов — GPS работает и без записи поездки.
    private var monitorCount = 0
    private var lastTrackPublish = Date.distantPast
    private var staleCheckToken = 0
    /// Для экрана разработчика Lab: циклы опроса адаптера (не @Published — экран обновляет их сам по таймеру).
    private(set) var pollCycles = 0
    private(set) var lastPollDuration: TimeInterval?
    private(set) var lastPollAt: Date?

    /// Аккумулятор (Lab): замеры напряжения превращаются в события покоя, пуска и зарядки.
    private var battery = BatteryWatch(stoppedAt: BatteryPrefs.stoppedAt)
    /// Блок двигателя отвечает (зажигание включено), хотя двигатель не работает.
    private var ignitionOn = false
    /// Когда на стоянке последний раз проверяли блок двигателя (запрос в шину).
    private var parkedProbeAt = Date.distantPast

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
        // Поездки, которые не успели или не смогли записаться в прошлый раз (B1, B2).
        flushQueue()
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
        liveSpeed = nil
        liveRPM = nil
        syncEngineConfig()
        raw { .linkLost(t: $0) }
        apply(engine.linkLost(at: Date()))
        if draft != nil {
            status = "Связь с адаптером пропала — жду"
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
                self.ignitionOn = false
                // Lab: на стоянке в шину машины не стучимся каждые 3 секунды — только напряжение и редкие проверки.
                if self.parkedModeAllowed {
                    self.parkedProbeAt = Date()
                    self.parked(token)
                    return
                }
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
        if parkedModeAllowed {
            ignitionOn = reading.rpm != nil
            parkedProbeAt = Date()
            parked(token)
            return
        }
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
        let measured: [(LiveParam, Double?)] = [(.rpm, reading.rpm), (.speed, reading.speed), (.fuelRate, reading.maf),
                                                (.coolant, reading.coolant), (.fuelLevel, reading.fuelLevel),
                                                (.load, reading.load), (.voltage, reading.voltage)]
        for (param, value) in measured where value != nil { liveStamps[param] = now }

        let obd = OBDReading(rpm: reading.rpm, speed: reading.speed, maf: reading.maf,
                             coolant: reading.coolant, fuelLevel: reading.fuelLevel)
        raw { .obd(t: $0, rpm: obd.rpm, speed: obd.speed, maf: obd.maf, coolant: obd.coolant, fuelLevel: obd.fuelLevel) }
        syncEngineConfig()
        let effects = engine.obd(obd, at: now)
        if AppVariant.newInterface {
            ignitionOn = reading.rpm != nil
            if let voltage = reading.voltage { feedBattery(battery.sample(voltage + BatteryPrefs.offset, at: now)) }
            if let coolant = reading.coolant { feedBattery(battery.coolant(coolant, at: now)) }
            feedBattery(battery.engine(running: engineAlive, at: now))
        }
        guard draft != nil || !effects.isEmpty else {
            status = reading.rpm == nil ? "Адаптер на связи, зажигание выключено" : "Адаптер на связи, двигатель не работает"
            return
        }
        apply(effects)
        guard draft != nil else { return }
        publishDraft()
        if draft?.manual == true {
            status = "Запись по GPS (адаптер на связи)"
        } else {
            status = obd.isAlive ? "Идёт запись поездки" : "Двигатель заглушён — жду продолжения"
        }
    }

    // MARK: - Стоянка (Lab)

    /// Двигатель не работает и поездки нет — опрос переходит в режим стоянки.
    private var parkedModeAllowed: Bool { AppVariant.newInterface && draft == nil && !engineAlive }

    /// Режим стоянки: напряжение раз в секунду (его меряет адаптер, машина не задействована), при просадке —
    /// как можно чаще, чтобы поймать провал при пуске; блок двигателя — раз в 2 с при включённом зажигании,
    /// иначе раз в 20–60 с. Подскок напряжения до зарядного — двигатель заведён, сразу проверяем обороты.
    private func parked(_ token: Int) {
        guard token == pollToken, link.isReady else { return }
        let now = Date()
        let sinceProbe = now.timeIntervalSince(parkedProbeAt)
        let probeEvery = ParkedPoll.probeInterval(now: now, stoppedAt: battery.stoppedAt, ignitionOn: ignitionOn)
        if sinceProbe >= probeEvery || (battery.running && sinceProbe >= 2) {
            parkedProbeAt = now
            probeEngine(token)
            return
        }
        link.send("ATRV", timeout: 2) { [weak self] response in
            guard let self, token == self.pollToken else { return }
            let at = Date()
            self.lastActivity = at
            if let raw = response.flatMap(OBDMath.voltage) {
                self.liveVoltage = raw
                self.liveStamps[.voltage] = at
                self.feedBattery(self.battery.sample(raw + BatteryPrefs.offset, at: at))
            }
            let wait = ParkedPoll.voltageInterval(now: at, burstUntil: self.battery.burstUntil)
            if wait < 0.1 {
                self.parked(token)
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.parked(token) }
            }
        }
    }

    /// Один запрос оборотов: заведён — обычный опрос и запись поездки; нет — дальше стоянка.
    private func probeEngine(_ token: Int) {
        guard !supported.isEmpty else {
            bootstrap(token)
            return
        }
        link.send("010C", timeout: 3) { [weak self] response in
            guard let self, token == self.pollToken else { return }
            self.lastActivity = Date()
            let rpm = response.flatMap(OBDMath.rpm)
            self.ignitionOn = rpm != nil
            if let rpm, rpm > 0 {
                self.cycle(token)
                return
            }
            self.status = rpm == nil ? "Адаптер на связи, зажигание выключено" : "Адаптер на связи, двигатель не работает"
            self.parked(token)
        }
    }

    private func feedBattery(_ events: [BatteryEvent]) {
        BatteryPrefs.stoppedAt = battery.stoppedAt
        BatteryStore.shared.add(events)
        if let volts = battery.lastVolts, let at = battery.lastAt {
            let state = battery.running ? "Двигатель работает" : (ignitionOn ? "Зажигание включено" : "Стоянка")
            BatteryStore.shared.live(volts, at: at, state: state)
        }
    }

    /// Настройки, которые владелец может поменять на ходу.
    private func syncEngineConfig() {
        engine.config.stopTimeout = CarPrefs.stopTimeoutSeconds
    }

    /// Выполнить то, что решил движок поездки.
    private func apply(_ effects: [TripEngine.Effect]) {
        for effect in effects {
            switch effect {
            case let .began(manual):
                began(manual: manual)
            case .saveDraft:
                saveDraft()
            case let .finished(finished, reason):
                finishTrip(finished, reason: reason)
            }
        }
    }

    private func publishDraft() {
        guard let draft else { return }
        liveDistanceKm = draft.distanceKm
        liveFuelLiters = draft.hasFuel ? draft.fuelLiters * CarPrefs.fuelCorrection : nil
        // Расчётный остаток в баке убывает на израсходованное с прошлого обновления.
        let burned = engine.takeBurnedFuel(correction: CarPrefs.fuelCorrection)
        let defaults = UserDefaults.standard
        let tank = defaults.double(forKey: CarPrefs.tankLiters)
        if burned > 0, tank > 0 {
            defaults.set(max(0, tank - burned), forKey: CarPrefs.tankLiters)
        }
        liveStart = draft.start
        // Карту обновляем не чаще раза в 3 с: очистка трека на длинной поездке не бесплатная.
        if Date().timeIntervalSince(lastTrackPublish) >= 3 {
            lastTrackPublish = Date()
            liveTrack = TrackCleaner.clean(draft.track)
        }
    }

    // MARK: - Поездка

    /// Движок начал поездку.
    private func began(manual: Bool) {
        // Lab (D): машина поехала — напоминание об оплате парковки больше не нужно.
        if AppVariant.newInterface { Task { @MainActor in ParkingReminders.cancelLatest() } }
        isRecording = true
        isManual = manual
        liveStart = draft?.start
        liveDistanceKm = 0
        liveFuelLiters = nil
        liveTrack = []
        lastTrackPublish = .distantPast
        startLocation()
        if let query = CarPrefs.selectedOdometerQuery, canBus {
            readOdometer(query) { [weak self] km, _ in
                if let km { self?.engine.update { $0.odoStart = km } }
            }
        }
    }

    /// Движок закончил поездку.
    private func finishTrip(_ finished: TripDraft, reason: TripEndReason) {
        isRecording = false
        isManual = false
        liveStart = nil
        liveTrack = []
        if monitorCount == 0 { stopLocation() }
        status = link.isReady ? "Адаптер на связи, двигатель не работает" : "Жду адаптер — заведите машину"
        // B1: сначала поездка ложится в очередь на диске, и только потом удаляется черновик.
        let query = reason == .recovered ? nil : CarPrefs.selectedOdometerQuery
        let wantsOdometer = query != nil && canBus && link.isReady
        var pending = PendingTrip(draft: finished, reason: reason, finishedAt: Date(), needsOdometer: wantsOdometer)
        let price = UserDefaults.standard.double(forKey: CarPrefs.fuelPrice)
        pending.fuelPrice = price > 0 ? price : nil
        let record = TripRecord(draft: finished, uid: pending.id, odoEnd: nil)
        lastSummary = TripSummary(record: record, reason: reason, fuelFactor: CarPrefs.fuelCorrection,
                                  fuelPrice: UserDefaults.standard.double(forKey: CarPrefs.fuelPrice),
                                  save: record.isLongEnough(minKm: CarPrefs.minTripKm) ? .saving : .tooShort)
        enqueue(pending)
        guard wantsOdometer, let query else {
            flushQueue()
            return
        }
        // Одометр в конце — не дольше 10 секунд; не ответил — поездка записывается без него.
        var answered = false
        let done: (Double?) -> Void = { [weak self] km in
            guard let self, !answered else { return }
            answered = true
            pending.odoEnd = km
            pending.odometerDone = true
            self.enqueue(pending)
            self.flushQueue()
        }
        readOdometer(query) { km, _ in done(km) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { done(nil) }
    }

    /// Поездка без связи и без работающего двигателя дольше положенного — закрываем.
    private func finishIfStale() {
        syncEngineConfig()
        apply(engine.tick(at: Date()))
    }

    // MARK: - Парковка

    /// Запомнить, что машина оставлена в текущей точке (кнопка «Я припарковался здесь»).
    func saveParkingHere() {
        guard let coordinate = liveCoordinate else { return }
        parkHere(lat: coordinate.latitude, lon: coordinate.longitude, automatic: false, date: Date(), accuracy: liveAccuracy)
    }

    /// Новое место парковки; старые храним только последние 20.
    private func parkHere(lat: Double, lon: Double, automatic: Bool, date: Date, accuracy: Double? = nil) {
        let uid = UUID().uuidString
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            if AppVariant.newInterface, automatic {
                // Lab (D): запоздавшая автоматическая точка не заменяет свежую ручную парковку.
                var latest = FetchDescriptor<ParkingSpot>(sortBy: [SortDescriptor(\.date, order: .reverse)])
                latest.fetchLimit = 1
                let last = (try? context.fetch(latest))?.first
                guard ParkingRules.shouldSaveAutomatic(at: date, latest: last.map { ($0.date, $0.automatic) }) else { return }
            }
            let spot = ParkingSpot(lat: lat, lon: lon, automatic: automatic, date: date)
            spot.uid = uid
            spot.accuracy = accuracy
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
        raw { .startManual(t: $0) }
        apply(engine.startManual(at: Date()))
        status = "Запись по GPS"
    }

    /// Закончить текущую запись (ручную или автоматическую) прямо сейчас.
    func stopTrip() {
        if draft != nil { raw { .stop(t: $0) } }
        apply(engine.stop(at: Date()))
    }

    // MARK: - Экран приборов

    /// Экран приборов открыт: GPS нужен и без записи поездки.
    func startMonitoring() {
        monitorCount += 1
        if LabScreenshot.isActive { return }
        refreshLocationAccess()
        startLocation()
    }

    func stopMonitoring() {
        monitorCount = max(0, monitorCount - 1)
        if monitorCount == 0, draft == nil { stopLocation() }
    }

    /// Проверка «не пора ли закрыть поездку», пока адаптер молчит. Повторяется, пока поездка идёт без адаптера:
    /// GPS может продлевать поездку (B4), и одной проверки уже мало.
    private func scheduleStaleCheck() {
        staleCheckToken += 1
        let token = staleCheckToken
        let delay = CarPrefs.stopTimeoutSeconds + 2
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, token == self.staleCheckToken else { return }
            self.finishIfStale()
            if self.draft != nil, !self.link.isReady { self.scheduleStaleCheck() }
        }
    }

    // MARK: - Lab: сырые данные и симулятор

    /// Запись сырых данных поездки — только в Lab, по кнопке на экране разработчика. Файл остаётся на телефоне.
    private(set) lazy var rawRecorder: RawTripRecorder? = {
        guard AppVariant.isLab,
              let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let name = AppVariant.isDemo ? "lab-demo-raw-trip.jsonl" : "lab-car-raw-trip.jsonl"
        return RawTripRecorder(url: support.appendingPathComponent(name))
    }()

    private func raw(_ make: (Double) -> RawEvent) {
        guard let rawRecorder, rawRecorder.isRecording else { return }
        rawRecorder.append(make(rawRecorder.t(Date())))
    }

    /// Включить или выключить запись сырых данных (экран Lab).
    func setRawRecording(_ on: Bool) {
        guard let rawRecorder else { return }
        if on {
            do {
                try rawRecorder.start(at: Date(), app: AppVariant.version + " " + AppVariant.gitCommit)
            } catch {
                saveProblem = "Запись сырых данных не началась: \(error.localizedDescription)"
            }
        } else {
            rawRecorder.stop()
        }
        objectWillChange.send()
    }

    /// Демо-режим Lab: положить поездки симулятора в очередь и записать в демо-журнал обычным путём (B1).
    func storeSimulatedTrips(_ finished: [TripSimulator.Finished]) {
        guard AppVariant.isDemo else { return }
        for trip in finished {
            enqueue(PendingTrip(draft: trip.draft, reason: trip.reason, finishedAt: Date(), needsOdometer: false))
        }
        flushQueue()
    }

    // MARK: - Очередь записи (B1, B2)

    /// Законченные поездки ждут записи в журнал здесь — по файлу на поездку.
    private lazy var queue: TripQueue = {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return TripQueue(folder: support.appendingPathComponent(AppVariant.tripQueueFolderName, isDirectory: true))
    }()
    /// Поездки, которые не удалось даже положить в очередь на диске (диск полон) — держим в памяти и повторяем.
    private var unqueued: [PendingTrip] = []
    private var retryScheduled = false
    /// Сколько поездок ждут записи в журнал.
    @Published private(set) var pendingTrips = 0
    /// Почему поездки не записываются; nil — всё в порядке.
    @Published private(set) var saveProblem: String?

    /// Для экрана разработчика Lab: очередь (число поездок, нечитаемые файлы, размер).
    var queueInfo: (count: Int, unreadable: Int, bytes: Int) {
        let loaded = queue.load()
        return (loaded.trips.count + unqueued.count, loaded.unreadable, queue.bytes)
    }

    private func enqueue(_ pending: PendingTrip) {
        do {
            try queue.put(pending)
            unqueued.removeAll { $0.id == pending.id }
            // Черновик больше не нужен: поездка лежит в очереди.
            if draft == nil { removeDraftFile() }
        } catch {
            unqueued.removeAll { $0.id == pending.id }
            unqueued.append(pending)
            saveProblem = "Поездку не удалось сохранить на телефоне: \(error.localizedDescription). Повторю."
        }
    }

    /// Записать в журнал всё, что ждёт в очереди. Файл удаляется только после подтверждённой записи.
    func flushQueue() {
        // Сначала — то, что не легло на диск.
        for pending in unqueued { enqueue(pending) }
        let diskQueue = self.queue
        let loaded = diskQueue.load()
        let now = Date()
        let ready = loaded.trips.filter { $0.isReady(at: now) }
        let minKm = CarPrefs.minTripKm
        Task { @MainActor [weak self] in
            let journal = SwiftDataJournal(store: MainStore.shared)
            var failures: [String] = []
            for pending in ready {
                let outcome = TripCommit.commit(pending, queue: diskQueue, journal: journal, minKm: minKm)
                switch outcome {
                case let .inserted(record):
                    self?.tripStored(record, draft: pending.draft)
                case .alreadyStored, .tooShort:
                    break
                case let .failed(message):
                    failures.append(message)
                }
                self?.updateSummary(id: pending.id, outcome: outcome)
            }
            guard let self else { return }
            let left = diskQueue.load()
            self.pendingTrips = left.trips.count + self.unqueued.count
            if let storeProblem = MainStore.shared.problem {
                self.saveProblem = "База на телефоне не открылась (\(storeProblem)). Поездки ждут в очереди и попадут в журнал после перезапуска приложения."
            } else if let first = failures.first {
                self.saveProblem = "Поездка не записалась в журнал: \(first). Повторю."
            } else if left.unreadable > 0 {
                self.saveProblem = "В очереди \(left.unreadable) нечитаемых файлов — они не удалены, их можно посмотреть в отчёте Lab."
            } else if self.unqueued.isEmpty {
                self.saveProblem = nil
            }
            // Неудача или поездки ждут одометр — повторяем через минуту.
            if self.pendingTrips > 0, !self.retryScheduled, MainStore.shared.problem == nil {
                self.retryScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                    self?.retryScheduled = false
                    self?.flushQueue()
                }
            }
        }
    }

    /// Сводка на вкладке «Поездка» показывает, записана ли поездка.
    private func updateSummary(id: String, outcome: TripCommit.Outcome) {
        guard var summary = lastSummary, summary.id == id else { return }
        switch outcome {
        case .inserted, .alreadyStored: summary.save = .saved
        case .tooShort: summary.save = .tooShort
        case .failed: summary.save = .waiting(MainStore.shared.problem != nil
                                              ? "база не открылась — поездка ждёт в очереди"
                                              : "не записалась — повторю через минуту")
        }
        lastSummary = summary
    }

    /// Поездка впервые записана в журнал: парковка, уведомление, адреса. При повторной попытке не повторяется.
    private func tripStored(_ record: TripRecord, draft: TripDraft) {
        let uid = record.uid
        if CarPrefs.flag(CarPrefs.notify) {
            let correction = CarPrefs.fuelCorrection
            Self.notify(km: record.distanceKm, duration: record.duration, liters: record.fuelLiters.map { $0 * correction }, uid: uid)
        }
        // Конец поездки — место парковки.
        if let last = draft.track.last {
            parkHere(lat: last.lat, lon: last.lon, automatic: true, date: draft.lastAlive)
        }
        // Остаток топлива — заново по журналу; превышения — по ограничениям OpenStreetMap.
        if AppVariant.newInterface {
            let track = record.track
            Self.checkGap(before: record)
            Task { @MainActor in
                FuelStore.shared.recompute()
                await SpeedingStore.shared.analyze(uid: uid, track: track)
            }
        }
        resolvePlace(record.track.first) { name in Self.update(uid: uid) { $0.startPlace = name } }
        resolvePlace(record.track.last) { name in Self.update(uid: uid) { $0.endPlace = name } }
    }

    /// Прореживает длинный ряд до заданного числа точек, сохраняя первую и последнюю.
    static func thin<T>(_ items: [T], limit: Int) -> [T] { Series.thin(items, limit: limit) }

    /// Новая поездка началась не там, где закончилась предыдущая (дальше 300 м и не сразу) — машину перегоняли
    /// без записи: предложить добавить поездку без записи (решение 36).
    private static func checkGap(before record: TripRecord) {
        let start = record.start
        let uid = record.uid
        let first = record.track.first
        Task { @MainActor in
            let context = MainStore.shared.container.mainContext
            var descriptor = FetchDescriptor<CarTrip>(predicate: #Predicate { $0.end <= start && $0.uid != uid },
                                                      sortBy: [SortDescriptor(\.end, order: .reverse)])
            descriptor.fetchLimit = 1
            guard let previous = try? context.fetch(descriptor).first,
                  let gap = VirtualTrip.gap(previousEnd: previous.track.last, previousEndDate: previous.end,
                                            previousName: previous.endPlace, nextStart: first, nextStartDate: start,
                                            nextName: "") else { return }
            MissedTripStore.shared.add(gap)
        }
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
              let saved = try? JSONDecoder().decode(TripDraft.self, from: data) else { return }
        // Давно прерванная поездка закрывается, недавняя — продолжается (ручная ждёт дольше: её заканчивает владелец).
        syncEngineConfig()
        apply(engine.resume(saved, at: Date()))
        guard let resumed = draft else { return }
        isRecording = true
        isManual = resumed.manual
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
            liveGPSAt = latest.timestamp
            liveAccuracy = latest.horizontalAccuracy >= 0 ? latest.horizontalAccuracy : nil
            liveAltitude = latest.verticalAccuracy >= 0 ? latest.altitude : nil
            liveCourse = latest.course >= 0 ? latest.course : nil
            if latest.horizontalAccuracy >= 0, latest.horizontalAccuracy <= 65 { liveCoordinate = latest.coordinate }
        }
        if let latest = locations.last { checkDrivingWithoutAdapter(latest) }
        if rawRecorder?.isRecording == true {
            for location in locations {
                let t = rawRecorder?.t(location.timestamp) ?? 0
                raw { _ in .gps(t: t, lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                                accuracy: location.horizontalAccuracy, speed: location.speed,
                                altitude: location.verticalAccuracy >= 0 ? location.altitude : nil) }
            }
        }
        guard draft != nil else { return }
        syncEngineConfig()
        for location in locations {
            let fix = GPSFix(lat: location.coordinate.latitude, lon: location.coordinate.longitude,
                             accuracy: location.horizontalAccuracy, speed: location.speed,
                             altitude: location.verticalAccuracy >= 0 ? location.altitude : nil, at: location.timestamp)
            apply(engine.gps(fix))
        }
        // Адаптер молчит, машина стоит: поездку закрывает время (движок решает сам, когда пора).
        apply(engine.tick(at: Date()))
        guard draft != nil else { return }
        // Адаптер молчит, а машина едет — пробег на экране идёт по GPS.
        if !engineAlive { publishDraft() }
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

#if LAB
extension CarTripService {
    /// Снимки экрана Lab: искусственное состояние (без адаптера, GPS и реальных мест).
    func applyScreenshot(_ state: LabScreenshot.State) {
        let future = Date().addingTimeInterval(24 * 3600)
        pollToken += 1
        screenshotLinkUp = state.obd
        liveStamps = [:]
        if state.obd {
            liveSpeed = state.speed
            liveRPM = state.speed > 0 ? 2100 : 780
            liveFuelRate = state.speed > 0 ? 6.4 : 0.8
            liveCoolant = 89
            liveVoltage = 14.1
            for param in LiveParam.allCases { liveStamps[param] = future }
            liveFuelLevel = nil
            liveStamps[.fuelLevel] = nil
        } else {
            liveSpeed = nil
            liveRPM = nil
            liveFuelRate = nil
        }
        liveGPSSpeed = state.speed
        liveGPSAt = future
        isRecording = state.recording
        isManual = state.recording && !state.obd
        liveStart = state.recording ? Date().addingTimeInterval(-23 * 60) : nil
        liveDistanceKm = state.recording ? 14.6 : 0
        liveFuelLiters = state.recording && state.obd ? 1.07 : nil
        status = state.recording ? "Идёт запись поездки" : "Демо: снимок экрана"
        if let summary = state.summary { lastSummary = summary }
    }
}
#endif

