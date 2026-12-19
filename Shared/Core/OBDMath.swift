import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// Расчёты по OBD2, не зависящие от Bluetooth: разбор ответов адаптера и формулы.
enum OBDMath {
    /// Стехиометрическое соотношение воздуха к бензину и плотность бензина, г/л.
    static let airFuelRatio = 14.7
    static let petrolDensity = 745.0

    /// Расход топлива, л/с, по массовому расходу воздуха, г/с.
    static func fuelRate(mafGramsPerSecond: Double) -> Double {
        mafGramsPerSecond / (airFuelRatio * petrolDensity)
    }

    /// Чистит ответ адаптера: убирает пробелы, переводы строк, приглашение и служебные строки.
    static func clean(_ response: String) -> String {
        response
            .replacingOccurrences(of: ">", with: "")
            .components(separatedBy: CharacterSet(charactersIn: "\r\n"))
            .map { $0.replacingOccurrences(of: " ", with: "").uppercased() }
            .filter { !$0.isEmpty && !$0.hasPrefix("SEARCHING") && !$0.hasPrefix("BUSINIT") }
            .joined(separator: "\n")
    }

    /// Байты данных после заголовка ответа (например, «410D» для запроса 010D).
    /// Берётся первая строка с таким заголовком — ответ блока двигателя.
    static func payload(_ response: String, prefix: String) -> [UInt8]? {
        for line in clean(response).components(separatedBy: "\n") {
            guard let range = line.range(of: prefix) else { continue }
            let hex = String(line[range.upperBound...])
            var bytes: [UInt8] = []
            var index = hex.startIndex
            while let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) {
                guard let byte = UInt8(hex[index..<next], radix: 16) else { break }
                bytes.append(byte)
                index = next
            }
            if !bytes.isEmpty { return bytes }
        }
        return nil
    }

    /// Скорость, км/ч (010D).
    static func speed(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "410D"), b.count >= 1 else { return nil }
        return Double(b[0])
    }

    /// Расчётная нагрузка двигателя, % (0104).
    static func load(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "4104"), b.count >= 1 else { return nil }
        return Double(b[0]) * 100 / 255
    }

    /// Напряжение на разъёме, В — ответ адаптера на ATRV, например «14.1V».
    static func voltage(_ response: String) -> Double? {
        let digits = response.filter { $0.isNumber || $0 == "." }
        guard let value = Double(digits), value > 5, value < 20 else { return nil }
        return value
    }

    /// Обороты двигателя, об/мин (010C).
    static func rpm(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "410C"), b.count >= 2 else { return nil }
        return (Double(b[0]) * 256 + Double(b[1])) / 4
    }

    /// Массовый расход воздуха, г/с (0110).
    static func maf(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "4110"), b.count >= 2 else { return nil }
        return (Double(b[0]) * 256 + Double(b[1])) / 100
    }

    /// Температура охлаждающей жидкости, °C (0105).
    static func coolant(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "4105"), b.count >= 1 else { return nil }
        return Double(b[0]) - 40
    }

    /// Уровень топлива, % (012F).
    static func fuelLevel(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "412F"), b.count >= 1 else { return nil }
        return Double(b[0]) * 100 / 255
    }

    /// Поддерживаемые параметры из ответа на 0100 / 0120 / 0140: номера PID.
    static func supported(_ response: String, base: Int) -> Set<Int> {
        let prefix = String(format: "41%02X", base)
        guard let b = payload(response, prefix: prefix), b.count >= 4 else { return [] }
        var result: Set<Int> = []
        for (byteIndex, byte) in b.prefix(4).enumerated() {
            for bit in 0..<8 where byte & (0x80 >> UInt8(bit)) != 0 {
                result.insert(base + byteIndex * 8 + bit + 1)
            }
        }
        return result
    }

    /// Одометр из ответа на фирменный запрос Toyota 22 0103: байт единиц (1 — км, 2 — мили) и 3 байта пробега.
    static func odometerUDS(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "620103"), b.count >= 4 else { return nil }
        let raw = Double(b[1]) * 65_536 + Double(b[2]) * 256 + Double(b[3])
        switch b[0] {
        case 1: return raw
        case 2: return raw * 1.609344
        default: return nil
        }
    }

    /// Одометр из ответа на запрос Toyota 21 28: 3 байта, километры.
    static func odometerLocal(_ response: String) -> Double? {
        guard let b = payload(response, prefix: "6128"), b.count >= 3 else { return nil }
        return Double(b[0]) * 65_536 + Double(b[1]) * 256 + Double(b[2])
    }

    /// Расстояние между двумя точками по дуге большого круга, км.
    static func haversineKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6371.0088
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * atan2(sqrt(a), sqrt(1 - a))
    }
}
