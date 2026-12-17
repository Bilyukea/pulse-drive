import Foundation

/// Точка маршрута поездки.
struct TripPoint: Codable, Hashable {
    /// Секунды от начала поездки.
    var t: Double
    var lat: Double
    var lon: Double
    /// Скорость в этой точке, км/ч (адаптер или GPS); nil — не записана (поездки до версии 0.8.1).
    var kmh: Double? = nil
}

/// Посекундный отсчёт параметров движения для журнала и ползунка на карте.
struct TripSample: Codable, Hashable, Identifiable {
    /// Секунды от начала поездки.
    var t: Double
    /// Скорость, км/ч (адаптер, иначе GPS).
    var kmh: Double?
    /// Обороты двигателя, об/мин.
    var rpm: Double?
    /// Мгновенный расход топлива, л/ч (оценка по расходу воздуха).
    var lph: Double?
    /// Высота над уровнем моря, м (GPS).
    var alt: Double?
    var id: Double { t }
}

/// Отсчёт скорости для графика.
struct TripSpeedSample: Codable, Hashable, Identifiable {
    /// Секунды от начала поездки.
    var t: Double
    /// Скорость, км/ч.
    var kmh: Double
    var id: Double { t }
}
