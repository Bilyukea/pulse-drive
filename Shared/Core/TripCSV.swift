import Foundation

/// Выгрузка журнала пробегов в CSV.
///
/// Файл собирается заново при каждом нажатии и получает своё имя с датой и временем (B6): в «Поделиться»
/// никогда не уходит прошлая выгрузка. UTF-8 с BOM и строки через CRLF — так кириллицу правильно открывает Excel.
/// Текст, начинающийся с «=», «+», «-», «@», предваряется апострофом, чтобы таблица не выполнила его как формулу.
enum TripCSV {
    struct Row {
        var start: Date
        var end: Date
        var from: String
        var to: String
        var km: Double
        var kmObd: Double
        var kmGps: Double
        var durationMinutes: Double
        var avgKmh: Double
        var maxKmh: Double
        var fuelLiters: Double?
        var litersPer100: Double?
        var odoStartKm: Double?
        var odoEndKm: Double?
        var note: String
    }

    static let header = "start,end,from,to,km,km_obd,km_gps,duration_min,avg_kmh,max_kmh,fuel_l,l_per_100km,odo_start_km,odo_end_km,note"

    static func text(_ rows: [Row], timeZone: TimeZone = .current) -> String {
        let iso = ISO8601DateFormatter()
        iso.timeZone = timeZone
        func field(_ text: String) -> String {
            var safe = text
            if let first = safe.first, "=+-@\t\r".contains(first) { safe = "'" + safe }
            return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        func number(_ value: Double?, _ digits: Int = 2) -> String {
            guard let value else { return "" }
            return String(format: "%.\(digits)f", value)
        }
        let lines = rows.sorted { $0.start < $1.start }.map { row in
            [iso.string(from: row.start), iso.string(from: row.end), field(row.from), field(row.to),
             number(row.km), number(row.kmObd), number(row.kmGps),
             number(row.durationMinutes, 0), number(row.avgKmh, 1), number(row.maxKmh, 0),
             number(row.fuelLiters), number(row.litersPer100, 1),
             number(row.odoStartKm, 0), number(row.odoEndKm, 0), field(row.note)].joined(separator: ",")
        }
        return ([header] + lines).joined(separator: "\r\n")
    }

    /// Содержимое файла.
    static func data(_ rows: [Row], timeZone: TimeZone = .current) -> Data {
        Data([0xEF, 0xBB, 0xBF]) + Data(text(rows, timeZone: timeZone).utf8)
    }

    /// Имя файла выгрузки.
    static func fileName(at date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return "pulse-drive-trips-\(formatter.string(from: date)).csv"
    }
}
