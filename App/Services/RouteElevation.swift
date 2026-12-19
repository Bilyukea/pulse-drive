import Foundation
import CoreLocation

/// Профиль высот маршрута: точки через каждые 100 м, высоты из Open-Meteo (бесплатно, без ключа,
/// до 100 точек за запрос). Считает набор и сброс высоты — всего по маршруту и оставшиеся впереди.
struct ElevationProfile: Equatable {
    /// Расстояние от начала маршрута до точки, м.
    var distances: [Double]
    /// Высота точки над уровнем моря, м.
    var heights: [Double]

    var length: Double { distances.last ?? 0 }

    /// Набор и сброс высоты на участке от `from` метров от начала маршрута до конца.
    /// Перепады меньше 3 м не считаются: это шум модели рельефа, а не подъём.
    func climb(from start: Double = 0) -> (up: Double, down: Double) {
        guard let first = distances.firstIndex(where: { $0 >= start }) else { return (0, 0) }
        var up = 0.0, down = 0.0
        var anchor = heights[first]
        for height in heights[first...].dropFirst() {
            let delta = height - anchor
            guard abs(delta) >= 3 else { continue }
            if delta > 0 { up += delta } else { down -= delta }
            anchor = height
        }
        return (up, down)
    }
}

enum RouteElevation {
    static let spacing = 100.0
    private static let batch = 100

    /// Высоты уже запрошенных точек — при перестроении маршрута общие участки не запрашиваются заново.
    private static var cache: [String: Double] = [:]
    private static let lock = NSLock()

    /// Точки через каждые `spacing` метров вдоль линии маршрута.
    static func sample(_ path: [CLLocationCoordinate2D]) -> (points: [CLLocationCoordinate2D], distances: [Double]) {
        guard var previous = path.first else { return ([], []) }
        var points = [previous], distances = [0.0]
        var travelled = 0.0, nextMark = spacing
        for coordinate in path.dropFirst() {
            let a = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
            let segment = a.distance(from: CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude))
            while segment > 0, travelled + segment >= nextMark {
                let t = (nextMark - travelled) / segment
                points.append(CLLocationCoordinate2D(
                    latitude: previous.latitude + (coordinate.latitude - previous.latitude) * t,
                    longitude: previous.longitude + (coordinate.longitude - previous.longitude) * t))
                distances.append(nextMark)
                nextMark += spacing
            }
            travelled += segment
            previous = coordinate
        }
        if let last = path.last, travelled > (distances.last ?? 0) + 1 {
            points.append(last)
            distances.append(travelled)
        }
        return (points, distances)
    }

    /// Профиль высот для линии маршрута; nil — не удалось получить высоты.
    static func profile(for path: [CLLocationCoordinate2D]) async -> ElevationProfile? {
        guard PrivacySettings.isEnabled(.elevation) else { return nil }
        let (points, distances) = sample(path)
        guard points.count >= 2 else { return nil }
        var heights = [Double?](repeating: nil, count: points.count)
        var missing: [Int] = []
        lock.lock()
        for (index, point) in points.enumerated() {
            if let height = cache[key(point)] { heights[index] = height } else { missing.append(index) }
        }
        lock.unlock()

        // По 100 точек за запрос, не больше четырёх запросов одновременно.
        let chunks = stride(from: 0, to: missing.count, by: batch).map { Array(missing[$0..<min($0 + batch, missing.count)]) }
        for group in stride(from: 0, to: chunks.count, by: 4).map({ Array(chunks[$0..<min($0 + 4, chunks.count)]) }) {
            let results = await withTaskGroup(of: ([Int], [Double]?).self) { tasks in
                for chunk in group {
                    tasks.addTask { (chunk, await fetch(chunk.map { points[$0] })) }
                }
                var collected: [([Int], [Double]?)] = []
                for await result in tasks { collected.append(result) }
                return collected
            }
            for (chunk, values) in results {
                guard let values, values.count == chunk.count else { return nil }
                lock.lock()
                for (index, value) in zip(chunk, values) {
                    heights[index] = value
                    cache[key(points[index])] = value
                }
                lock.unlock()
            }
        }
        let filled = heights.compactMap { $0 }
        guard filled.count == points.count else { return nil }
        return ElevationProfile(distances: distances, heights: filled)
    }

    private static func key(_ point: CLLocationCoordinate2D) -> String {
        String(format: "%.4f,%.4f", point.latitude, point.longitude)
    }

    private static func fetch(_ points: [CLLocationCoordinate2D]) async -> [Double]? {
        let latitudes = points.map { String(format: "%.5f", $0.latitude) }.joined(separator: ",")
        let longitudes = points.map { String(format: "%.5f", $0.longitude) }.joined(separator: ",")
        guard let url = URL(string: "https://api.open-meteo.com/v1/elevation?latitude=\(latitudes)&longitude=\(longitudes)") else {
            return nil
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(nanoseconds: 1_500_000_000) }
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let values = json["elevation"] as? [Double] else { continue }
            return values
        }
        return nil
    }
}
