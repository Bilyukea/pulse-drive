import Foundation

/// Операции над рядами отсчётов поездки.
enum Series {
    /// Прореживает длинный ряд до заданного числа точек, сохраняя первую и последнюю.
    static func thin<T>(_ items: [T], limit: Int) -> [T] {
        guard items.count > limit, limit > 2 else { return items }
        let step = Double(items.count - 1) / Double(limit - 1)
        return (0..<limit).map { items[min(items.count - 1, Int((Double($0) * step).rounded()))] }
    }
}
