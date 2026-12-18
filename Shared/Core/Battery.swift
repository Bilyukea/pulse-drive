import Foundation

// Аккумулятор 12 В (Lab). У машины нет датчика аккумулятора: тока и ёмкости OBD не отдаёт, только напряжение
// (ATRV — его измеряет сам адаптер на разъёме, шину машины не трогает). Отсюда три оценки:
// заряд по напряжению покоя, состояние по провалу при пуске и разряд на стоянке; плюс проверка зарядки.

/// Замер аккумулятора в журнале.
struct BatteryEvent: Codable, Equatable, Identifiable {
    enum Kind: String, Codable {
        /// Напряжение покоя на стоянке.
        case rest
        /// Пуск двигателя: напряжение перед пуском и минимум под стартером.
        case crank
        /// Напряжение зарядки через 2–10 минут после пуска.
        case charge
    }

    var id = UUID()
    var kind: Kind
    var date: Date
    /// rest — напряжение покоя; crank — перед пуском; charge — зарядки.
    var volts: Double
    /// crank — минимум при пуске.
    var minVolts: Double?
    /// rest — часов с остановки двигателя.
    var hoursParked: Double?
    /// crank — завёлся ли двигатель.
    var started: Bool?
    /// Температура охлаждающей жидкости сразу после пуска, °C (после долгой стоянки ≈ температура воздуха).
    var temperature: Double?
    /// crank — сколько замеров напряжения попало в провал.
    var samples: Int?
}

enum BatteryMath {
    /// Заряд по напряжению покоя (свинцово-кислотный аккумулятор, около 25 °C, после нескольких часов покоя).
    static let socTable: [(volts: Double, percent: Double)] = [
        (11.89, 0), (12.06, 25), (12.24, 50), (12.45, 75), (12.65, 100),
    ]

    static func stateOfCharge(restVolts: Double) -> Double {
        guard let first = socTable.first, let last = socTable.last else { return 0 }
        if restVolts <= first.volts { return 0 }
        if restVolts >= last.volts { return 100 }
        for (low, high) in zip(socTable, socTable.dropFirst()) where restVolts <= high.volts {
            let part = (restVolts - low.volts) / (high.volts - low.volts)
            return low.percent + part * (high.percent - low.percent)
        }
        return 100
    }

    /// Нижняя граница напряжения под стартером для исправного аккумулятора — как в нагрузочной проверке:
    /// 9,6 В при +21 °C и ниже на холоде.
    static let crankLimitTable: [(temperature: Double, volts: Double)] = [
        (-18, 8.5), (-12, 8.7), (-7, 8.9), (-1, 9.1), (4, 9.3), (10, 9.4), (16, 9.5), (21, 9.6),
    ]

    static func crankLimit(temperature: Double?) -> Double {
        guard let temperature else { return 9.6 }
        guard let first = crankLimitTable.first, let last = crankLimitTable.last else { return 9.6 }
        if temperature <= first.temperature { return first.volts }
        if temperature >= last.temperature { return last.volts }
        for (low, high) in zip(crankLimitTable, crankLimitTable.dropFirst()) where temperature <= high.temperature {
            let part = (temperature - low.temperature) / (high.temperature - low.temperature)
            return low.volts + part * (high.volts - low.volts)
        }
        return 9.6
    }

    enum Verdict: Equatable {
        case good, attention, bad
    }

    /// Пуск: ниже границы — слабый, до границы +0,4 В — внимание.
    static func crankVerdict(minVolts: Double, temperature: Double?) -> Verdict {
        let limit = crankLimit(temperature: temperature)
        if minVolts < limit { return .bad }
        if minVolts < limit + 0.4 { return .attention }
        return .good
    }

    /// Заряд по напряжению покоя: меньше 50 % — плохо (сульфатация), меньше 75 % — внимание.
    static func restVerdict(volts: Double) -> Verdict {
        let soc = stateOfCharge(restVolts: volts)
        if soc < 50 { return .bad }
        if soc < 75 { return .attention }
        return .good
    }

    /// Зарядка: 13,5–14,9 В — норма.
    static func chargeVerdict(volts: Double) -> Verdict {
        if volts < 13.2 || volts > 15.2 { return .bad }
        if volts < 13.5 || volts > 14.9 { return .attention }
        return .good
    }

    /// Утечка на стоянке, мА: до 50 — норма, до 100 — повышенная, больше — высокая.
    static func drainVerdict(milliamps: Double) -> Verdict {
        if milliamps > 100 { return .bad }
        if milliamps > 50 { return .attention }
        return .good
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
    }
}

/// Слежение за напряжением: из потока замеров ATRV получаются события покоя, пуска и зарядки.
struct BatteryWatch {
    struct Config {
        /// Провал ниже напряжения «до» на столько — крутит стартер.
        var crankDrop = 0.8
        /// Просадка на столько — включили зажигание: замеряем часто, пуск может быть сейчас.
        var ignitionDrop = 0.2
        /// Напряжение, при котором работает генератор — двигатель заведён.
        var runningVolts = 13.3
        /// Первый замер покоя — через столько после остановки, дальше — с этим шагом.
        var restAfter: TimeInterval = 2 * 3600
        var restEvery: TimeInterval = 3600
        /// Окно замера зарядки после пуска.
        var chargeFrom: TimeInterval = 120
        var chargeTo: TimeInterval = 600
        /// Частые замеры после просадки.
        var burstAfterCrank: TimeInterval = 6
        var burstAfterIgnition: TimeInterval = 15
    }

    var config = Config()
    private(set) var running = false
    /// Когда остановлен двигатель (сервис хранит между запусками приложения).
    private(set) var stoppedAt: Date?
    private(set) var startedAt: Date?
    /// До этого момента напряжение замеряется как можно чаще.
    private(set) var burstUntil: Date?
    /// Последнее напряжение и когда.
    private(set) var lastVolts: Double?
    private(set) var lastAt: Date?

    private var recent: [(at: Date, volts: Double)] = []
    private var crank: (before: Double, min: Double, at: Date, count: Int)?
    /// Провал закончился — ждём, завёлся ли двигатель и какая температура.
    private var pending: BatteryEvent?
    private var pendingAt: Date?
    private var lastRestAt: Date?
    private var charge: [Double] = []
    private var chargeDone = false
    private var highCount = 0
    private var temperature: (value: Double, at: Date)?

    init(stoppedAt: Date? = nil) {
        self.stoppedAt = stoppedAt
    }

    /// Двигатель заведён или заглушён (по оборотам из OBD или по напряжению).
    mutating func engine(running now: Bool, at time: Date) -> [BatteryEvent] {
        guard now != running else { return [] }
        // Обороты не прочитались, а генератор ещё заряжает — двигатель на самом деле работает.
        if !now, let lastVolts, let lastAt, lastVolts >= config.runningVolts, time.timeIntervalSince(lastAt) < 15 {
            return []
        }
        running = now
        var events: [BatteryEvent] = []
        if now {
            startedAt = time
            charge = []
            chargeDone = false
            if pending != nil { pending?.started = true }
        } else {
            stoppedAt = time
            lastRestAt = nil
            events += finishCharge(at: time)
        }
        events += settle(at: time)
        return events
    }

    /// Температура охлаждающей жидкости (сервис передаёт её, когда читает).
    mutating func coolant(_ value: Double, at time: Date) -> [BatteryEvent] {
        temperature = (value, time)
        return settle(at: time)
    }

    /// Новый замер напряжения.
    mutating func sample(_ volts: Double, at time: Date) -> [BatteryEvent] {
        lastVolts = volts
        lastAt = time
        var events: [BatteryEvent] = []
        defer {
            recent.append((time, volts))
            recent.removeAll { time.timeIntervalSince($0.at) > 20 }
        }

        // Генератор работает — двигатель заведён.
        highCount = volts >= config.runningVolts ? highCount + 1 : 0
        if highCount >= 2, !running { events += engine(running: true, at: time) }

        if var current = crank {
            current.min = min(current.min, volts)
            current.count += 1
            crank = current
            let recovered = volts > current.before - 0.3 && time.timeIntervalSince(current.at) > 0.3
            if recovered || time.timeIntervalSince(current.at) > 5 {
                crank = nil
                pending = BatteryEvent(kind: .crank, date: current.at, volts: current.before, minVolts: current.min,
                                       started: running ? true : nil, samples: current.count)
                pendingAt = time
            }
        } else if !running, let before = before(time) {
            if volts < before - config.crankDrop, before > 11 {
                crank = (before, volts, time, 1)
                burstUntil = max(burstUntil ?? .distantPast, time.addingTimeInterval(config.burstAfterCrank))
            } else if volts < before - config.ignitionDrop {
                burstUntil = max(burstUntil ?? .distantPast, time.addingTimeInterval(config.burstAfterIgnition))
            }
        }

        if running, let startedAt, !chargeDone {
            let since = time.timeIntervalSince(startedAt)
            if since >= config.chargeFrom, since <= config.chargeTo { charge.append(volts) }
            if since > config.chargeTo { events += finishCharge(at: time) }
        }

        if !running, crank == nil, let stoppedAt {
            let parked = time.timeIntervalSince(stoppedAt)
            let due = lastRestAt.map { time.timeIntervalSince($0) >= config.restEvery } ?? true
            if parked >= config.restAfter, due, let rest = steady(time) {
                lastRestAt = time
                events.append(BatteryEvent(kind: .rest, date: time, volts: rest, hoursParked: parked / 3600))
            }
        }

        events += settle(at: time)
        return events
    }

    /// Напряжение «до»: медиана замеров последних 10 секунд, без самого свежего.
    private func before(_ time: Date) -> Double? {
        let window = recent.filter { time.timeIntervalSince($0.at) <= 10 }.map(\.volts)
        guard window.count >= 2 else { return nil }
        return BatteryMath.median(window)
    }

    /// Ровное напряжение за последние 20 секунд (не меньше 5 замеров, разброс до 0,1 В) — медиана.
    private func steady(_ time: Date) -> Double? {
        let window = recent.map(\.volts) + [lastVolts].compactMap { $0 }
        guard window.count >= 5, let low = window.min(), let high = window.max(), high - low <= 0.1001 else { return nil }
        return BatteryMath.median(window)
    }

    private mutating func finishCharge(at time: Date) -> [BatteryEvent] {
        guard !chargeDone, charge.count >= 5, let value = BatteryMath.median(charge) else { return [] }
        chargeDone = true
        charge = []
        return [BatteryEvent(kind: .charge, date: time, volts: value)]
    }

    /// Отдать пуск в журнал, когда ясно, завёлся ли двигатель (и, если успеем, температура).
    private mutating func settle(at time: Date) -> [BatteryEvent] {
        guard var event = pending, let pendingAt else { return [] }
        let waited = time.timeIntervalSince(pendingAt)
        if event.started == true, let temperature, temperature.at >= event.date {
            event.temperature = temperature.value
        } else if event.started == true, waited < 60 {
            return []
        } else if event.started == nil {
            guard waited >= 20 else { return [] }
            event.started = false
        }
        pending = nil
        self.pendingAt = nil
        return [event]
    }
}

/// Как часто опрашивать адаптер, пока двигатель не работает (Lab): в шину машины — редко, напряжение — часто.
enum ParkedPoll {
    /// Пауза между замерами напряжения.
    static func voltageInterval(now: Date, burstUntil: Date?) -> TimeInterval {
        if let burstUntil, now < burstUntil { return 0.05 }
        return 1
    }

    /// Пауза между проверками блока двигателя (запрос в шину). Зажигание включено — часто;
    /// выключено — раз в 20 с первые 10 минут после остановки, потом раз в минуту.
    static func probeInterval(now: Date, stoppedAt: Date?, ignitionOn: Bool) -> TimeInterval {
        if ignitionOn { return 2 }
        if let stoppedAt, now.timeIntervalSince(stoppedAt) < 600 { return 20 }
        return 60
    }
}

/// Выводы по журналу замеров.
enum BatteryAnalysis {
    /// Провал при пуске: насколько он вырос с начала наблюдений (рост внутреннего сопротивления).
    struct CrankTrend: Equatable {
        /// Диапазон температур, в котором сравнивали.
        var band: String
        var baseline: Double
        var recent: Double
        var count: Int
        /// Изменение провала, доля: 0,2 — на 20 % глубже, чем в начале.
        var change: Double { baseline > 0 ? recent / baseline - 1 : 0 }
    }

    static func band(_ temperature: Double?) -> String {
        guard let temperature else { return "без температуры" }
        if temperature < 0 { return "ниже 0 °C" }
        if temperature < 10 { return "0…10 °C" }
        if temperature < 20 { return "10…20 °C" }
        if temperature < 40 { return "20…40 °C" }
        return "двигатель тёплый"
    }

    /// Пригодные пуски: двигатель завёлся, в провал попало не меньше 3 замеров, напряжение до пуска правдоподобное.
    static func usable(_ events: [BatteryEvent]) -> [BatteryEvent] {
        events.filter {
            $0.kind == .crank && $0.started == true && ($0.samples ?? 0) >= 3 && $0.volts >= 11.8
                && ($0.minVolts ?? 0) > 5
        }
        .sorted { $0.date < $1.date }
    }

    /// Сравнение первых и последних пусков в одном диапазоне температур (где пусков больше всего).
    /// Нужно не меньше 8 пусков: первые четыре — точка отсчёта, последние четыре — сейчас.
    static func crankTrend(_ events: [BatteryEvent], perSide: Int = 4) -> CrankTrend? {
        let cranks = usable(events)
        let groups = Dictionary(grouping: cranks) { band($0.temperature) }
        guard let best = groups.max(by: { $0.value.count < $1.value.count }),
              best.value.count >= perSide * 2 else { return nil }
        let name = best.key
        let items = best.value
        let drops = items.map { $0.volts - ($0.minVolts ?? $0.volts) }
        guard let baseline = BatteryMath.median(Array(drops.prefix(perSide))),
              let recent = BatteryMath.median(Array(drops.suffix(perSide))) else { return nil }
        return CrankTrend(band: name, baseline: baseline, recent: recent, count: items.count)
    }

    /// Сколько ещё пусков нужно до первого сравнения.
    static func cranksNeeded(_ events: [BatteryEvent], perSide: Int = 4) -> Int {
        let groups = Dictionary(grouping: usable(events)) { band($0.temperature) }
        let most = groups.values.map(\.count).max() ?? 0
        return max(0, perSide * 2 - most)
    }

    /// Разряд на одной стоянке.
    struct Drain: Equatable {
        var start: Date
        var hours: Double
        var fromVolts: Double
        var toVolts: Double
        /// Потеря заряда, % в сутки.
        var percentPerDay: Double
        /// Если известна ёмкость: А·ч в сутки и средний ток утечки.
        var ampHoursPerDay: Double?
        var milliamps: Double? { ampHoursPerDay.map { $0 / 24 * 1000 } }
    }

    /// Разряд по последней стоянке, где есть замеры покоя через 4 часа и больше и охвачено не меньше 6 часов.
    /// Замеры одной стоянки идут подряд с растущим временем стоянки и без разрывов больше двух часов.
    static func drain(_ events: [BatteryEvent], capacity: Double?, minStartHours: Double = 4,
                      minSpanHours: Double = 6) -> Drain? {
        let rests = events.filter { $0.kind == .rest && $0.hoursParked != nil }.sorted { $0.date < $1.date }
        var sessions: [[BatteryEvent]] = []
        for event in rests {
            if let last = sessions.last?.last, let lastHours = last.hoursParked, let hours = event.hoursParked,
               hours > lastHours, event.date.timeIntervalSince(last.date) <= 2 * 3600 + 60 {
                sessions[sessions.count - 1].append(event)
            } else {
                sessions.append([event])
            }
        }
        for session in sessions.reversed() {
            let settled = session.filter { ($0.hoursParked ?? 0) >= minStartHours }
            guard let first = settled.first, let last = settled.last else { continue }
            let hours = last.date.timeIntervalSince(first.date) / 3600
            guard hours >= minSpanHours else { continue }
            // Наклон по всем точкам (метод наименьших квадратов) — меньше зависит от шума в 0,1 В.
            let xs = settled.map { $0.date.timeIntervalSince(first.date) / 3600 }
            let ys = settled.map(\.volts)
            let meanX = xs.reduce(0, +) / Double(xs.count)
            let meanY = ys.reduce(0, +) / Double(ys.count)
            let sxx = zip(xs, xs).map { ($0 - meanX) * ($1 - meanX) }.reduce(0, +)
            let sxy = zip(xs, ys).map { ($0 - meanX) * ($1 - meanY) }.reduce(0, +)
            guard sxx > 0 else { continue }
            let slope = sxy / sxx
            let from = meanY - slope * meanX
            let to = from + slope * hours
            let lost = BatteryMath.stateOfCharge(restVolts: from) - BatteryMath.stateOfCharge(restVolts: to)
            let perDay = max(0, lost / hours * 24)
            let ampHours = capacity.flatMap { $0 > 0 ? perDay / 100 * $0 : nil }
            return Drain(start: first.date, hours: hours, fromVolts: from, toVolts: to,
                         percentPerDay: perDay, ampHoursPerDay: ampHours)
        }
        return nil
    }
}
