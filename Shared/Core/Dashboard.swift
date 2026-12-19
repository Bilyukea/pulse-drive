import Foundation

// Логика экрана «Поездка» и приборов (этап C): что показывать, насколько показания свежие,
// когда сворачивать приборы у манёвра. Без SwiftUI — проверяется тестами на Linux.

/// Параметр с адаптера.
enum LiveParam: String, CaseIterable, Codable {
    case speed, rpm, fuelRate, coolant, fuelLevel, voltage, load
}

/// Сколько секунд показание считается актуальным (C1). Значения начальные — уточняются на машине.
struct FreshnessConfig: Equatable {
    var speed: TimeInterval = 5
    var rpm: TimeInterval = 5
    var fuelRate: TimeInterval = 5
    var load: TimeInterval = 5
    var coolant: TimeInterval = 60
    var fuelLevel: TimeInterval = 60
    var voltage: TimeInterval = 30
    var gpsSpeed: TimeInterval = 5

    static let standard = FreshnessConfig()

    func maxAge(_ param: LiveParam) -> TimeInterval {
        switch param {
        case .speed: return speed
        case .rpm: return rpm
        case .fuelRate: return fuelRate
        case .load: return load
        case .coolant: return coolant
        case .fuelLevel: return fuelLevel
        case .voltage: return voltage
        }
    }
}

/// Последние показания с отметками времени.
struct LiveSnapshot {
    var values: [LiveParam: Double] = [:]
    var stamps: [LiveParam: Date] = [:]
    /// Связь с адаптером есть сейчас. Пропала — ни одно показание адаптера не считается актуальным.
    var linkUp = false
    var gpsSpeedKmh: Double?
    var gpsAt: Date?

    /// Показание, если оно свежее; иначе nil (не ноль).
    func fresh(_ param: LiveParam, now: Date, config: FreshnessConfig = .standard) -> Double? {
        guard linkUp, let value = values[param], let at = stamps[param],
              now.timeIntervalSince(at) <= config.maxAge(param) else { return nil }
        return value
    }

    /// Возраст показания, с; nil — показания не было.
    func age(_ param: LiveParam, now: Date) -> TimeInterval? {
        stamps[param].map { max(0, now.timeIntervalSince($0)) }
    }

    /// Последнее измерение любого параметра адаптера.
    var lastMeasurement: Date? { stamps.values.max() }
}

/// Откуда показание.
enum ValueSource: String, Equatable {
    case adapter = "адаптер"
    case gps = "GPS"
    case estimate = "расчёт"
}

/// Скорость для экрана: адаптер, если свежий, иначе GPS; без данных — nil, а не ноль.
struct SpeedReading: Equatable {
    var kmh: Double
    var source: ValueSource

    static func resolve(_ snapshot: LiveSnapshot, now: Date, config: FreshnessConfig = .standard) -> SpeedReading? {
        if let obd = snapshot.fresh(.speed, now: now, config: config) {
            return SpeedReading(kmh: obd, source: .adapter)
        }
        if let gps = snapshot.gpsSpeedKmh, let at = snapshot.gpsAt, now.timeIntervalSince(at) <= config.gpsSpeed, gps >= 0 {
            return SpeedReading(kmh: gps, source: .gps)
        }
        return nil
    }
}

/// Что сейчас с данными (C1): статус словами и значком, без цвета как единственного признака.
enum DataStatus: Equatable {
    case noData
    case adapterConnected
    case engineData
    case recordingOBD
    case recordingGPS

    var title: String {
        switch self {
        case .noData: return "Нет данных"
        case .adapterConnected: return "Адаптер подключён"
        case .engineData: return "Есть данные двигателя"
        case .recordingOBD: return "Идёт запись OBD"
        case .recordingGPS: return "Запись GPS"
        }
    }

    var icon: String {
        switch self {
        case .noData: return "questionmark.circle"
        case .adapterConnected: return "dot.radiowaves.left.and.right"
        case .engineData: return "engine.combustion"
        case .recordingOBD: return "record.circle"
        case .recordingGPS: return "location.circle"
        }
    }

    static func resolve(snapshot: LiveSnapshot, recording: Bool, now: Date, config: FreshnessConfig = .standard) -> DataStatus {
        let engineData = snapshot.fresh(.rpm, now: now, config: config) != nil
            || snapshot.fresh(.speed, now: now, config: config) != nil
        if recording { return engineData ? .recordingOBD : .recordingGPS }
        if engineData { return .engineData }
        if snapshot.linkUp { return .adapterConnected }
        return .noData
    }
}

/// Какое состояние главной вкладки «Поездка» показывать (C1). Запись, навигация и адаптер независимы.
enum TripScreen: String, Equatable {
    case parked
    case driving
    case navigation
    case summary

    /// - navigationActive: открыт маршрут (в том числе свёрнутый);
    /// - recording: идёт запись поездки;
    /// - moving: есть свежая скорость больше 3 км/ч;
    /// - summaryPending: закончилась поездка, а владелец ещё не закрыл сводку.
    static func resolve(navigationActive: Bool, recording: Bool, moving: Bool, summaryPending: Bool) -> TripScreen {
        if navigationActive { return .navigation }
        if recording || moving { return .driving }
        if summaryPending { return .summary }
        return .parked
    }
}

/// Параметр компактной группы приборов (C2). Значения совпадают с прежними ключами настройки.
enum DashGauge: String, CaseIterable, Codable {
    case rpm, instant, average, liters, cost, remaining, coolant, load, voltage
}

/// Профиль приборов (C2): готовый набор до трёх значений или свой.
enum GaugeProfile: String, CaseIterable, Codable, Identifiable {
    case city
    case highway
    case minimum
    case custom

    var id: String { rawValue }

    var title: String {
        switch self {
        case .city: return "Город"
        case .highway: return "Трасса"
        case .minimum: return "Минимум"
        case .custom: return "Свой"
        }
    }

    /// Набор по умолчанию. Ограничения на количество нет (владелец, 19.12.2026): у каждого профиля свой набор,
    /// приборы не поместились в строку — строка прокручивается.
    var defaultGauges: [DashGauge] {
        switch self {
        case .city: return [.instant, .average, .coolant]
        case .highway: return [.average, .remaining, .cost]
        case .minimum: return []
        case .custom: return [.rpm, .instant, .average]
        }
    }

    /// Приборы профиля: сохранённый владельцем набор или набор по умолчанию.
    func gauges(stored: [DashGauge]?) -> [DashGauge] {
        stored ?? defaultGauges
    }

    /// Совместимость: «Свой» — переданный набор, остальные — по умолчанию.
    func gauges(custom: [DashGauge]) -> [DashGauge] {
        self == .custom ? custom : defaultGauges
    }

    /// Что показать сейчас: значения без данных не выводятся (никаких «бак?» и рядов прочерков).
    func visible(stored: [DashGauge]?, available: Set<DashGauge>) -> [DashGauge] {
        gauges(stored: stored).filter(available.contains)
    }

    func visible(custom: [DashGauge], available: Set<DashGauge>) -> [DashGauge] {
        gauges(custom: custom).filter(available.contains)
    }

    static func parseCustom(_ stored: String) -> [DashGauge] {
        var seen = Set<DashGauge>()
        return stored.split(separator: ",").compactMap { DashGauge(rawValue: String($0)) }.filter { seen.insert($0).inserted }
    }

    static func storeCustom(_ gauges: [DashGauge]) -> String {
        gauges.map(\.rawValue).joined(separator: ",")
    }
}

/// Сворачивание приборов на подходе к манёвру (C2) с запасом, чтобы не мигало на границе.
struct ManeuverCollapse {
    var collapseMeters: Double = 250
    var collapseSeconds: Double = 15
    /// Развернуть, только когда манёвр явно далеко — дальше этого.
    var expandMeters: Double = 400
    var expandSeconds: Double = 25

    private(set) var collapsed = false
    private var collapsedStep: String?

    init() {}

    /// - stepID: какой манёвр ближайший (меняется после проезда);
    /// - meters: до него; speedKmh — текущая скорость (для оценки времени).
    /// Возвращает, свёрнуты ли вторичные показатели.
    @discardableResult
    mutating func update(stepID: String?, meters: Double?, speedKmh: Double?) -> Bool {
        guard let meters, stepID != nil else {
            collapsed = false
            collapsedStep = nil
            return collapsed
        }
        let seconds: Double? = (speedKmh ?? 0) > 3 ? meters / ((speedKmh ?? 0) / 3.6) : nil
        let close = meters <= collapseMeters || (seconds.map { $0 <= collapseSeconds } ?? false)
        let far = meters > expandMeters && (seconds.map { $0 > expandSeconds } ?? true)
        if !collapsed {
            if close {
                collapsed = true
                collapsedStep = stepID
            }
        } else if stepID != collapsedStep {
            // Манёвр пройден: следующий близко — остаёмся свёрнутыми, нет — возвращаем показатели.
            if close {
                collapsedStep = stepID
            } else {
                collapsed = false
                collapsedStep = nil
            }
        } else if far {
            // Тот же манёвр отдалился (маршрут перестроен) — развернуть. Между порогами ничего не меняется.
            collapsed = false
            collapsedStep = nil
        }
        return collapsed
    }
}

/// Источник звука и его приоритет (C2): навигация → голосовая команда → экскурсовод → медиа.
enum AudioSource: Int, CaseIterable, Comparable {
    case media = 0
    case guide = 1
    case voice = 2
    case navigation = 3

    static func < (lhs: AudioSource, rhs: AudioSource) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Кто сейчас звучит и что возобновлять после (C2). После прерывания возобновляется только то, что
/// играло до него и не было поставлено на паузу владельцем.
struct AudioArbiter {
    enum Action: Equatable {
        case pause(AudioSource)
        case resume(AudioSource)
    }

    /// Звучат сейчас.
    private(set) var playing: Set<AudioSource> = []
    /// Поставлены на паузу ради более важного звука — их можно вернуть.
    private(set) var suspended: Set<AudioSource> = []
    /// Владелец сам поставил на паузу — не возобновлять автоматически.
    private(set) var manuallyPaused: Set<AudioSource> = []
    /// Системное прерывание (звонок): всё, что играло, ждёт его окончания.
    private(set) var interrupted = false

    init() {}

    /// Можно ли сейчас начать этот звук: нет более важного звука и нет звонка.
    func mayStart(_ source: AudioSource) -> Bool {
        !interrupted && !playing.contains { $0 > source }
    }

    /// Звук начался. Всё менее важное ставится на паузу.
    mutating func began(_ source: AudioSource) -> [Action] {
        manuallyPaused.remove(source)
        suspended.remove(source)
        playing.insert(source)
        let lower = playing.filter { $0 < source }.sorted(by: >)
        for item in lower {
            playing.remove(item)
            suspended.insert(item)
        }
        return lower.map { .pause($0) }
    }

    /// Звук закончился. Возвращается самое важное из приостановленного, если ничего важнее не звучит.
    mutating func ended(_ source: AudioSource) -> [Action] {
        playing.remove(source)
        return resumeIfQuiet()
    }

    /// Источник закрыт совсем (окно видео закрыто, рассказ прерван): его не возобновлять.
    mutating func stopped(_ source: AudioSource) -> [Action] {
        suspended.remove(source)
        manuallyPaused.remove(source)
        return ended(source)
    }

    /// Владелец нажал паузу.
    mutating func pausedByOwner(_ source: AudioSource) {
        playing.remove(source)
        suspended.remove(source)
        manuallyPaused.insert(source)
    }

    /// Звонок или другое системное прерывание началось: всё звучащее приостановлено.
    mutating func interruptionBegan() -> [Action] {
        interrupted = true
        let paused = playing.sorted(by: >)
        suspended.formUnion(playing)
        playing = []
        return paused.map { .pause($0) }
    }

    /// Прерывание закончилось: возвращаем то, что играло до него (кроме поставленного на паузу владельцем).
    mutating func interruptionEnded() -> [Action] {
        interrupted = false
        return resumeIfQuiet()
    }

    private mutating func resumeIfQuiet() -> [Action] {
        guard !interrupted else { return [] }
        let loudest = playing.max()
        guard let next = suspended.subtracting(manuallyPaused).filter({ loudest == nil || $0 > loudest! }).max() else {
            return []
        }
        suspended.remove(next)
        playing.insert(next)
        return [.resume(next)]
    }
}

/// Повседневные голосовые команды приборов — распознаются на телефоне по готовому тексту (C2),
/// без сети и без Claude.
enum DashboardIntent: Equatable {
    case hideGauges
    case showGauges
    case showFuel
    case speedOnly
    case profile(GaugeProfile)

    static func parse(_ text: String) -> DashboardIntent? {
        let t = " " + text.lowercased().replacingOccurrences(of: "ё", with: "е") + " "
        func has(_ words: [String]) -> Bool { words.contains(where: t.contains) }
        if has(["только скорость", "одна скорость", "оставь скорость"]) { return .speedOnly }
        if has(["скрой прибор", "убери прибор", "спрячь прибор", "выключи прибор", "скрыть прибор"]) { return .hideGauges }
        if has(["покажи расход", "какой расход", "покажи топливо", "покажи потребление"]) { return .showFuel }
        if has(["покажи прибор", "верни прибор", "включи прибор", "показать прибор"]) { return .showGauges }
        if has(["режим город", "профиль город", "приборы город"]) { return .profile(.city) }
        if has(["режим трасс", "профиль трасс", "приборы трасс"]) { return .profile(.highway) }
        if has(["режим минимум", "профиль минимум", "минимум приборов"]) { return .profile(.minimum) }
        return nil
    }

    /// Ответ водителю.
    var reply: String {
        switch self {
        case .hideGauges: return "Скрываю приборы"
        case .showGauges: return "Показываю приборы"
        case .showFuel: return "Показываю расход"
        case .speedOnly: return "Только скорость"
        case .profile(let profile): return "Приборы: \(profile.title.lowercased())"
        }
    }
}

/// Итог только что закончившейся поездки — состояние «Завершение» вкладки «Поездка» (C1).
struct TripSummary: Equatable, Identifiable {
    enum SaveState: Equatable {
        /// Ждёт одометр или записи в журнал.
        case saving
        case saved
        /// Не записана — лежит в очереди, причина словами.
        case waiting(String)
        /// Короче порога — в журнал не пошла.
        case tooShort
    }

    var id: String
    var start: Date
    var end: Date
    var km: Double
    /// Топливо с поправочным коэффициентом, л; nil — расход не измерялся.
    var fuelLiters: Double?
    /// Расход измерен не на всём пути.
    var fuelPartial: Bool
    /// Стоимость топлива по цене на момент поездки, zł; nil — цены нет.
    var cost: Double?
    var parking: (lat: Double, lon: Double)?
    var save: SaveState
    var reason: TripEndReason

    var duration: TimeInterval { max(0, end.timeIntervalSince(start)) }

    init(record: TripRecord, reason: TripEndReason, fuelFactor: Double, fuelPrice: Double, save: SaveState) {
        id = record.uid
        start = record.start
        end = record.end
        km = record.distanceKm
        fuelLiters = record.fuelLiters.map { $0 * fuelFactor }
        fuelPartial = record.fuelIsPartial
        cost = fuelPrice > 0 ? fuelLiters.map { $0 * fuelPrice } : nil
        parking = record.track.last.map { ($0.lat, $0.lon) }
        self.save = save
        self.reason = reason
    }

    static func == (lhs: TripSummary, rhs: TripSummary) -> Bool {
        lhs.id == rhs.id && lhs.save == rhs.save && lhs.km == rhs.km && lhs.end == rhs.end
    }

    /// Показывать ли сводку: не закрыта владельцем и не старше двух часов.
    func isPending(now: Date, dismissedID: String?) -> Bool {
        dismissedID != id && now.timeIntervalSince(end) < 2 * 3600
    }
}

/// Масштаб карты навигатора по скорости (Lab): медленно — ближе, быстро — дальше, у манёвра — ближе.
/// Полосы с запасом и не чаще раза в несколько секунд, чтобы карта не «дышала» на границе.
struct SpeedZoom {
    struct Band {
        var upToKmh: Double
        var zoom: Float
    }

    static let bands: [Band] = [
        Band(upToKmh: 20, zoom: 18),
        Band(upToKmh: 45, zoom: 17.25),
        Band(upToKmh: 70, zoom: 16.5),
        Band(upToKmh: 100, zoom: 15.75),
        Band(upToKmh: .infinity, zoom: 15),
    ]

    var margin: Double = 5
    var minInterval: TimeInterval = 4
    /// На подходе к манёвру — на столько ближе.
    var maneuverBoost: Float = 0.75

    private(set) var band: Int?
    private(set) var applied: Float?
    private var changedAt: Date?

    init() {}

    static func bandIndex(for kmh: Double) -> Int {
        bands.firstIndex { kmh <= $0.upToKmh } ?? bands.count - 1
    }

    /// Новый масштаб, если его пора поменять; nil — оставить как есть.
    mutating func update(speedKmh: Double?, maneuverClose: Bool, now: Date) -> Float? {
        if let speedKmh, speedKmh >= 0 {
            let target = Self.bandIndex(for: speedKmh)
            if let current = band, target != current {
                let waited = changedAt.map { now.timeIntervalSince($0) >= minInterval } ?? true
                // Быстрее — только когда скорость заметно выше верхней границы текущей полосы;
                // медленнее — когда заметно ниже нижней.
                let clear = target > current
                    ? speedKmh > Self.bands[current].upToKmh + margin
                    : speedKmh < (current > 0 ? Self.bands[current - 1].upToKmh : 0) - margin
                if waited, clear {
                    band = target
                    changedAt = now
                }
            } else if band == nil {
                band = target
                changedAt = now
            }
        }
        guard let band else { return nil }
        let zoom = min(Self.bands[band].zoom + (maneuverClose ? maneuverBoost : 0), 18.5)
        guard zoom != applied else { return nil }
        applied = zoom
        return zoom
    }
}

/// Пройденная часть маршрута (Lab): точки, где машина уже проехала, с прореживанием по расстоянию.
struct TraveledPath {
    var minStepMeters: Double = 5
    private(set) var points: [(lat: Double, lon: Double)] = []

    init() {}

    /// true — точка добавлена (линию стоит перерисовать).
    @discardableResult
    mutating func add(lat: Double, lon: Double) -> Bool {
        if let last = points.last,
           OBDMath.haversineKm(lat1: last.lat, lon1: last.lon, lat2: lat, lon2: lon) * 1000 < minStepMeters {
            return false
        }
        points.append((lat, lon))
        return true
    }
}
