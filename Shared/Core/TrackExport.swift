import Foundation

/// Выгрузка треков за период (владелец, 30.12.2026): сводная таблица точек для разбора и KML для Google Earth.
enum TrackExport {
    /// Поездка для выгрузки.
    struct Trip {
        var uid: String
        var start: Date
        var end: Date
        var startPlace: String
        var endPlace: String
        var km: Double
        /// Литры с поправкой; nil — расход не измерялся.
        var liters: Double?
        var virtual: Bool
        var track: [TripPoint]
        var samples: [TripSample]
    }

    /// Google Earth (веб) принимает как объекты проекта до 10 000 объектов и 250 000 вершин за импорт,
    /// Мои карты Google — KML до 5 МБ. 100 000 вершин — около 2,5 МБ: проходит везде.
    static let maxVertices = 100_000

    // MARK: Прореживание (Дуглас — Пекер)

    /// Убрать точки, отклоняющиеся от линии меньше чем на `tolerance` м. Первая и последняя остаются.
    static func simplify(_ points: [TripPoint], tolerance: Double) -> [TripPoint] {
        guard points.count > 2, tolerance > 0 else { return points }
        let lat0 = points[0].lat * .pi / 180
        let xy = points.map { ($0.lon * 111_320 * cos(lat0), $0.lat * 110_540) }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack = [(0, points.count - 1)]
        while let range = stack.popLast() {
            let first = range.0, last = range.1
            guard last > first + 1 else { continue }
            let (ax, ay) = xy[first], (bx, by) = xy[last]
            let dx = bx - ax, dy = by - ay
            let length = (dx * dx + dy * dy).squareRoot()
            var farthest = first
            var maxDistance = 0.0
            for i in (first + 1)..<last {
                let (px, py) = xy[i]
                let distance = length > 0
                    ? abs(dy * px - dx * py + bx * ay - by * ax) / length
                    : ((px - ax) * (px - ax) + (py - ay) * (py - ay)).squareRoot()
                if distance > maxDistance {
                    maxDistance = distance
                    farthest = i
                }
            }
            if maxDistance > tolerance {
                keep[farthest] = true
                stack.append((first, farthest))
                stack.append((farthest, last))
            }
        }
        return zip(points, keep).compactMap { $1 ? $0 : nil }
    }

    /// Прорежённые треки всех поездок, чтобы в сумме уложиться в `budget` вершин: допуск растёт от 2 м вдвое.
    static func fit(_ tracks: [[TripPoint]], budget: Int = maxVertices) -> (tracks: [[TripPoint]], tolerance: Double) {
        var tolerance = 2.0
        var result = tracks.map { simplify($0, tolerance: tolerance) }
        while result.map(\.count).reduce(0, +) > budget, tolerance < 5_000 {
            tolerance *= 2
            result = tracks.map { simplify($0, tolerance: tolerance) }
        }
        return (result, tolerance)
    }

    // MARK: KML

    static func kml(_ trips: [Trip], title: String, calendar: Calendar = .current) -> String {
        let sorted = trips.sorted { $0.start < $1.start }.filter { $0.track.count >= 2 }
        let fitted = fit(sorted.map(\.track)).tracks
        let day = DateFormatter()
        day.locale = Locale(identifier: "ru_RU")
        day.calendar = calendar
        day.timeZone = calendar.timeZone
        day.dateFormat = "d MMMM yyyy"
        let time = DateFormatter()
        time.calendar = calendar
        time.timeZone = calendar.timeZone
        time.dateFormat = "HH:mm"

        var out = """
        <?xml version="1.0" encoding="UTF-8"?>
        <kml xmlns="http://www.opengis.net/kml/2.2">
        <Document>
        <name>\(escape(title))</name>
        <Style id="trip"><LineStyle><color>ff3a6bff</color><width>4</width></LineStyle></Style>
        <Style id="virtual"><LineStyle><color>ff00a5ff</color><width>3</width></LineStyle></Style>

        """
        var currentDay: String?
        for (trip, track) in zip(sorted, fitted) {
            let dayName = day.string(from: trip.start)
            if dayName != currentDay {
                if currentDay != nil { out += "</Folder>\n" }
                out += "<Folder><name>\(escape(dayName))</name>\n"
                currentDay = dayName
            }
            let km = String(format: "%.1f", trip.km).replacingOccurrences(of: ".", with: ",")
            let name = "\(time.string(from: trip.start))–\(time.string(from: trip.end)) · \(km) км"
                + (trip.virtual ? " · без записи" : "")
            var details: [String] = []
            let route = [trip.startPlace, trip.endPlace].filter { !$0.isEmpty }.joined(separator: " → ")
            if !route.isEmpty { details.append(route) }
            if let liters = trip.liters {
                details.append("Топливо ≈ " + String(format: "%.1f", liters).replacingOccurrences(of: ".", with: ",") + " л")
            }
            let coordinates = track.map { String(format: "%.6f,%.6f", $0.lon, $0.lat) }.joined(separator: " ")
            out += """
            <Placemark><name>\(escape(name))</name><description>\(escape(details.joined(separator: ". ")))</description>\
            <styleUrl>#\(trip.virtual ? "virtual" : "trip")</styleUrl>\
            <LineString><tessellate>1</tessellate><coordinates>\(coordinates)</coordinates></LineString></Placemark>

            """
        }
        if currentDay != nil { out += "</Folder>\n" }
        out += "</Document>\n</kml>\n"
        return out
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }

    // MARK: Сводная таблица точек

    static let csvHeader = "trip,time,lat,lon,speed_kmh,rpm,fuel_lph,alt_m,virtual"

    /// Все точки треков подряд; к точке — ближайший по времени отсчёт адаптера (не дальше 2 с).
    static func pointsCSV(_ trips: [Trip]) -> String {
        let iso = ISO8601DateFormatter()
        var lines = [csvHeader]
        for trip in trips.sorted(by: { $0.start < $1.start }) {
            let samples = trip.samples.sorted { $0.t < $1.t }
            var j = 0
            for point in trip.track {
                while j + 1 < samples.count, abs(samples[j + 1].t - point.t) <= abs(samples[j].t - point.t) { j += 1 }
                let sample = samples.indices.contains(j) && abs(samples[j].t - point.t) <= 2 ? samples[j] : nil
                let speed = point.kmh ?? sample?.kmh
                lines.append([
                    trip.uid,
                    iso.string(from: trip.start.addingTimeInterval(point.t)),
                    String(format: "%.6f", point.lat),
                    String(format: "%.6f", point.lon),
                    speed.map { String(format: "%.1f", $0) } ?? "",
                    sample?.rpm.map { String(format: "%.0f", $0) } ?? "",
                    sample?.lph.map { String(format: "%.2f", $0) } ?? "",
                    sample?.alt.map { String(format: "%.0f", $0) } ?? "",
                    trip.virtual ? "1" : "0",
                ].joined(separator: ","))
            }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
