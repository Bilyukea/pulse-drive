import Foundation

// Логика разделов этапа D без iOS: квоты маршрутов, парковка, диагностика, поиск без диакритики,
// качество покрытия и стоимость поездки.

// MARK: - Квоты маршрутов

/// Один вызов построения маршрута (D, «Квоты»): что, когда, почему и чем кончилось.
struct RouteCall: Codable, Equatable {
    enum Reason: String, Codable {
        case start
        case reroute
        case addStop
        case removeStop
    }

    var at: Date
    var reason: Reason
    /// Случайный короткий номер сеанса навигатора — без связи с устройством и владельцем.
    var session: String
    /// ok / код ответа SDK / limit / demo / pending.
    var result: String
    /// Увеличил ли вызов локальный счётчик приложения.
    var counted: Bool
    /// Значение локального счётчика после вызова.
    var countAfter: Int
}

/// Журнал вызовов маршрутов. Локальный счётчик приложения, вызовы SDK и фактическая тарификация Google — разные
/// вещи: приложение знает первые два, тарификацию показывает только консоль Google Cloud.
struct RouteQuotaLog: Codable, Equatable {
    static let keep = 300

    private(set) var calls: [RouteCall] = []

    mutating func add(_ call: RouteCall) {
        calls.append(call)
        if calls.count > Self.keep { calls.removeFirst(calls.count - Self.keep) }
    }

    /// Обновить результат последнего вызова сеанса (ответ SDK приходит позже).
    mutating func finish(session: String, result: String) {
        guard let index = calls.lastIndex(where: { $0.session == session && $0.result == "pending" }) else { return }
        calls[index].result = result
    }

    struct Day: Equatable {
        /// Вызовов построения маршрута (setDestinations) за день.
        var sdkCalls: Int
        var succeeded: Int
        /// Увеличений локального счётчика.
        var counted: Int
        /// Отказано без вызова SDK (предел, демо).
        var refused: Int
        /// Сеансов навигатора.
        var sessions: Int
    }

    func day(_ date: Date, calendar: Calendar = .current) -> Day {
        let today = calls.filter { calendar.isDate($0.at, inSameDayAs: date) }
        let sdk = today.filter { $0.result != "limit" && $0.result != "demo" }
        return Day(sdkCalls: sdk.count,
                   succeeded: sdk.filter { $0.result == "ok" }.count,
                   counted: today.filter(\.counted).count,
                   refused: today.count - sdk.count,
                   sessions: Set(today.map(\.session)).count)
    }

    static func newSession() -> String {
        String(UUID().uuidString.prefix(8)).lowercased()
    }

    /// Повторное нажатие «Поехали» в ту же точку, пока навигатор уже ведёт туда, — не новый маршрут.
    static func isSameDestination(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double)) -> Bool {
        OBDMath.haversineKm(lat1: a.lat, lon1: a.lon, lat2: b.lat, lon2: b.lon) < 0.03
    }
}

// MARK: - Парковка

enum ParkingRules {
    /// Сохранять ли автоматическую точку парковки (конец поездки), если последняя парковка — ручная.
    /// Ручная, сохранённая не раньше чем за 15 минут до конца поездки, свежее запоздавшей автоматической.
    static func shouldSaveAutomatic(at date: Date, latest: (date: Date, automatic: Bool)?) -> Bool {
        guard let latest, !latest.automatic else { return true }
        return latest.date < date.addingTimeInterval(-15 * 60)
    }

    /// Когда напомнить о конце оплаты: за `lead` до срока; nil — срок прошёл или почти прошёл.
    static func reminderDate(paidUntil: Date?, lead: TimeInterval = 10 * 60, now: Date) -> Date? {
        guard let paidUntil else { return nil }
        let fire = paidUntil.addingTimeInterval(-lead)
        if fire > now { return fire }
        return paidUntil.timeIntervalSince(now) > 60 ? now.addingTimeInterval(5) : nil
    }
}

// MARK: - Поиск без диакритики

enum TextFold {
    /// «Łódź, Świętokrzyska» → «lodz, swietokrzyska»; «Ёлки» → «елки». Для сравнения, не для показа.
    static func fold(_ text: String) -> String {
        let special: [Character: String] = ["ł": "l", "Ł": "l", "ё": "е", "Ё": "е", "ß": "ss", "đ": "d", "Đ": "d"]
        var mapped = ""
        for char in text { mapped += special[char] ?? String(char) }
        return mapped.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
            .lowercased()
    }

    static func matches(_ text: String, query: String) -> Bool {
        let q = fold(query).trimmingCharacters(in: .whitespaces)
        return q.isEmpty || fold(text).contains(q)
    }
}

// MARK: - Качество покрытия и стоимость поездки

enum TripQuality {
    struct Coverage: Equatable {
        /// Доля пробега по адаптеру и по GPS, 0…1; у старых поездок без участков — nil.
        var obd: Double
        var gps: Double
        /// Доля пробега, где измерялся расход.
        var fuel: Double
    }

    static func coverage(_ segments: [TripSegment]) -> Coverage? {
        let total = TripSegments.km(segments)
        guard total > 0 else { return nil }
        let obd = TripSegments.km(segments.filter { $0.source == .obd })
        return Coverage(obd: obd / total, gps: (total - obd) / total, fuel: TripSegments.fueledKm(segments) / total)
    }

    /// Стоимость топлива. Цена на момент поездки — точная оценка; без неё — по текущей цене, и это помечается.
    static func cost(fuelLiters: Double?, factor: Double, priceAtTrip: Double?, currentPrice: Double)
        -> (value: Double, byCurrentPrice: Bool)? {
        guard let fuelLiters else { return nil }
        if let priceAtTrip, priceAtTrip > 0 { return (fuelLiters * factor * priceAtTrip, false) }
        guard currentPrice > 0 else { return nil }
        return (fuelLiters * factor * currentPrice, true)
    }
}

// MARK: - Диагностика

/// Обезличенный отчёт диагностики (D): без VIN, координат, ключей и идентификаторов устройства.
enum DiagnosticsReport {
    struct PIDLine: Codable, Equatable {
        var pid: String
        var name: String
        var declared: Bool
        var read: Bool
        var value: Double?
        var unit: String
        var ageSeconds: Double?
    }

    /// Название и единица стандартного PID режима 01.
    static let pidNames: [Int: (String, String)] = [
        0x04: ("Нагрузка двигателя", "%"), 0x05: ("Температура охлаждающей жидкости", "°C"),
        0x0C: ("Обороты", "об/мин"), 0x0D: ("Скорость", "км/ч"), 0x10: ("Расход воздуха (MAF)", "г/с"),
        0x2F: ("Уровень топлива", "%"), 0x42: ("Напряжение блока управления", "В"),
        0x0F: ("Температура воздуха на впуске", "°C"), 0x11: ("Положение дроссельной заслонки", "%"),
        0x1F: ("Время с запуска двигателя", "с"), 0x46: ("Температура окружающего воздуха", "°C"),
        0x5E: ("Расход топлива", "л/ч"), 0xA6: ("Одометр", "км"),
    ]

    /// Убирает из строки журнала адаптера то, что может указать на машину или человека: VIN, координаты,
    /// MAC/UUID. Строки идентификации адаптера («IOS-Vlink», «ELM327 v2.2») остаются как есть.
    static func sanitize(_ line: String) -> String {
        var text = line
        let patterns = [
            "\\b[A-HJ-NPR-Z0-9]{17}\\b",                                      // VIN
            "-?\\d{1,3}\\.\\d{4,}\\s*,\\s*-?\\d{1,3}\\.\\d{4,}",              // координаты
            "\\b[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\\b", // UUID
            "\\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\\b",                       // MAC
            "(sk-ant-|AIza)[A-Za-z0-9_\\-]{10,}",                              // ключи
        ]
        for pattern in patterns {
            text = text.replacingOccurrences(of: pattern, with: "[скрыто]", options: .regularExpression)
        }
        return text
    }

    static func pidHex(_ pid: Int) -> String {
        let hex = String(pid, radix: 16, uppercase: true)
        return hex.count < 2 ? "0" + hex : hex
    }

    static func make(appVersion: String, adapterID: String, protocolName: String, declared: Set<Int>,
                     lines: [PIDLine], log: [String]) throws -> Data {
        struct Report: Codable {
            var format = "pulse-drive-diagnostics"
            var version = 1
            var app: String
            var adapter: String
            var protocolName: String
            var declaredPIDs: [String]
            var parameters: [PIDLine]
            var log: [String]
        }
        let report = Report(app: appVersion, adapter: sanitize(adapterID), protocolName: protocolName,
                            declaredPIDs: declared.sorted().map { pidHex($0) },
                            parameters: lines, log: log.suffix(200).map(sanitize))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(report)
    }
}
