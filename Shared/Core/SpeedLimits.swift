import Foundation

/// Дорога из OpenStreetMap с ограничением скорости.
struct LimitedRoad: Equatable {
    var highway: String
    /// Ограничение, км/ч; nil — неизвестно.
    var limit: Double?
    /// Ограничение не указано на дороге, а выведено из общего правила (тип дороги или «PL:urban»).
    var implicit: Bool
    var nodes: [(lat: Double, lon: Double)]

    static func == (lhs: LimitedRoad, rhs: LimitedRoad) -> Bool {
        lhs.highway == rhs.highway && lhs.limit == rhs.limit && lhs.implicit == rhs.implicit
            && lhs.nodes.map(\.lat) == rhs.nodes.map(\.lat) && lhs.nodes.map(\.lon) == rhs.nodes.map(\.lon)
    }
}

/// Ограничения скорости OpenStreetMap: разбор тегов и сравнение с треком поездки.
enum SpeedLimits {
    /// Ограничения по умолчанию в Польше (тег «PL:…»).
    static let polishDefaults: [String: Double] = [
        "pl:urban": 50, "pl:rural": 90, "pl:motorway": 140, "pl:expressway": 120, "pl:living_street": 20,
        "pl:zone20": 20, "pl:zone30": 30,
    ]

    /// Типы дорог, по которым ездят машины.
    static let roadTypes = [
        "motorway", "motorway_link", "trunk", "trunk_link", "primary", "primary_link", "secondary", "secondary_link",
        "tertiary", "tertiary_link", "unclassified", "residential", "living_street", "service", "road",
    ]

    /// Ограничение по тегам дороги. Без явного — только где правило однозначно: автомагистраль 140,
    /// жилая зона 20, «maxspeed:type»/«source:maxspeed» = «PL:urban»/«PL:rural». Остальное — неизвестно
    /// (в Польше в населённом пункте 50, за ним 90, а границы населённых пунктов размечены не везде).
    static func limit(tags: [String: String]) -> (limit: Double, implicit: Bool)? {
        for key in ["maxspeed", "maxspeed:forward", "maxspeed:backward"] {
            if let value = tags[key], let parsed = parse(value) { return (parsed, key != "maxspeed" ? false : isImplicit(value)) }
        }
        for key in ["maxspeed:type", "source:maxspeed", "zone:maxspeed"] {
            if let value = tags[key]?.lowercased(), let known = polishDefaults[value] { return (known, true) }
        }
        switch tags["highway"] {
        case "motorway": return (140, true)
        case "living_street": return (20, true)
        default: return nil
        }
    }

    /// «50», «50 mph», «PL:urban», «none» → км/ч или nil.
    static func parse(_ value: String) -> Double? {
        let text = value.trimmingCharacters(in: .whitespaces).lowercased()
        if let known = polishDefaults[text] { return known }
        let parts = text.split(separator: ";").first.map(String.init) ?? text
        let digits = parts.prefix { $0.isNumber || $0 == "." }
        guard let number = Double(digits), number > 0 else { return nil }
        return parts.contains("mph") ? (number * 1.609).rounded() : number
    }

    private static func isImplicit(_ value: String) -> Bool {
        polishDefaults[value.trimmingCharacters(in: .whitespaces).lowercased()] != nil
    }

    // MARK: Сравнение с треком

    /// Итог по поездке.
    struct Stats: Codable, Equatable {
        /// Путь с известным ограничением и без него, км.
        var knownKm = 0.0
        var unknownKm = 0.0
        /// Путь с превышением больше чем на 5, 10 и 20 км/ч, км.
        var overKm = 0.0
        var over10Km = 0.0
        var over20Km = 0.0
        /// Время с превышением больше чем на 5 км/ч, с.
        var overSeconds = 0.0
        /// Наибольшее превышение, км/ч, при каком ограничении и где (секунда поездки).
        var maxExcess = 0.0
        var maxLimit: Double?
        var maxAtSecond: Double?
        /// Ограничения, выведенные из общего правила, на этой доле пути с известным ограничением.
        var implicitKm = 0.0

        /// Доля пути с превышением (больше 5 км/ч) среди пути с известным ограничением.
        var overShare: Double { knownKm > 0 ? overKm / knownKm : 0 }
        var coverage: Double { knownKm + unknownKm > 0 ? knownKm / (knownKm + unknownKm) : 0 }

        mutating func add(_ other: Stats) {
            knownKm += other.knownKm
            unknownKm += other.unknownKm
            overKm += other.overKm
            over10Km += other.over10Km
            over20Km += other.over20Km
            overSeconds += other.overSeconds
            implicitKm += other.implicitKm
            if other.maxExcess > maxExcess {
                maxExcess = other.maxExcess
                maxLimit = other.maxLimit
                maxAtSecond = other.maxAtSecond
            }
        }
    }

    /// Порог «превышения»: меньше 5 км/ч — погрешность GPS и спидометра.
    static let tolerance = 5.0

    /// Каждый отрезок трека (между соседними точками) сопоставляется с ближайшей дорогой в пределах `radius` м,
    /// идущей в ту же сторону (расхождение направлений до 35°). Скорость — средняя по концам отрезка.
    static func analyze(track: [TripPoint], roads: [LimitedRoad], radius: Double = 25) -> Stats {
        var stats = Stats()
        guard track.count >= 2 else { return stats }
        for (a, b) in zip(track, track.dropFirst()) {
            let meters = distance(a.lat, a.lon, b.lat, b.lon)
            let seconds = b.t - a.t
            guard meters > 0.5, seconds > 0 else { continue }
            let measured = [a.kmh, b.kmh].compactMap { $0 }
            let speed = measured.isEmpty ? meters / seconds * 3.6 : measured.reduce(0, +) / Double(measured.count)
            guard speed >= 5 else { continue }
            let km = meters / 1000
            let mid = ((a.lat + b.lat) / 2, (a.lon + b.lon) / 2)
            let heading = bearing(a.lat, a.lon, b.lat, b.lon)
            guard let road = nearest(mid, heading: heading, roads: roads, radius: radius), let limit = road.limit else {
                stats.unknownKm += km
                continue
            }
            stats.knownKm += km
            if road.implicit { stats.implicitKm += km }
            let excess = speed - limit
            if excess > tolerance {
                stats.overKm += km
                stats.overSeconds += seconds
            }
            if excess > 10 { stats.over10Km += km }
            if excess > 20 { stats.over20Km += km }
            if excess > stats.maxExcess {
                stats.maxExcess = excess
                stats.maxLimit = limit
                stats.maxAtSecond = (a.t + b.t) / 2
            }
        }
        return stats
    }

    /// Ближайшая дорога к точке, по направлению совпадающая с движением (дороги без направления — в обе стороны).
    static func nearest(_ point: (Double, Double), heading: Double, roads: [LimitedRoad], radius: Double) -> LimitedRoad? {
        var best: (road: LimitedRoad, meters: Double)?
        for road in roads {
            for (p, q) in zip(road.nodes, road.nodes.dropFirst()) {
                let meters = distanceToSegment(point, (p.lat, p.lon), (q.lat, q.lon))
                guard meters <= radius else { continue }
                let roadHeading = bearing(p.lat, p.lon, q.lat, q.lon)
                var difference = abs(roadHeading - heading).truncatingRemainder(dividingBy: 180)
                if difference > 90 { difference = 180 - difference }
                guard difference <= 35 else { continue }
                if best == nil || meters < best!.meters { best = (road, meters) }
            }
        }
        return best?.road
    }

    // MARK: Геометрия (сфера, для коротких расстояний — плоская проекция)

    static func distance(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let r = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let h = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180) * sin(dLon / 2) * sin(dLon / 2)
        return 2 * r * asin(min(1, sqrt(h)))
    }

    /// Направление, градусы 0…360 от севера.
    static func bearing(_ lat1: Double, _ lon1: Double, _ lat2: Double, _ lon2: Double) -> Double {
        let y = (lon2 - lon1) * cos((lat1 + lat2) / 2 * .pi / 180)
        let x = lat2 - lat1
        let degrees = atan2(y, x) * 180 / .pi
        return degrees < 0 ? degrees + 360 : degrees
    }

    static func distanceToSegment(_ p: (Double, Double), _ a: (Double, Double), _ b: (Double, Double)) -> Double {
        let scale = cos(p.0 * .pi / 180)
        let meters = 111_320.0
        let px = p.1 * scale * meters, py = p.0 * meters
        let ax = a.1 * scale * meters, ay = a.0 * meters
        let bx = b.1 * scale * meters, by = b.0 * meters
        let dx = bx - ax, dy = by - ay
        let length = dx * dx + dy * dy
        let t = length > 0 ? max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / length)) : 0
        let cx = ax + t * dx, cy = ay + t * dy
        return ((px - cx) * (px - cx) + (py - cy) * (py - cy)).squareRoot()
    }

    // MARK: Запрос Overpass

    /// Запрос дорог вдоль трека (не больше `maxPoints` точек полилинии) с их тегами и геометрией.
    static func overpassQuery(track: [TripPoint], radius: Int = 30, maxPoints: Int = 120) -> String? {
        guard track.count >= 2 else { return nil }
        let step = max(1, Int((Double(track.count) / Double(maxPoints)).rounded(.up)))
        var points = stride(from: 0, to: track.count, by: step).map { track[$0] }
        if let last = track.last, points.last != last { points.append(last) }
        let line = points.map { String(format: "%.5f,%.5f", $0.lat, $0.lon) }.joined(separator: ",")
        let types = roadTypes.joined(separator: "|")
        return "[out:json][timeout:25];way(around:\(radius),\(line))[highway~\"^(\(types))$\"];out tags geom;"
    }

    /// Разбор ответа Overpass.
    static func roads(fromOverpass data: Data) -> [LimitedRoad] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let elements = json["elements"] as? [[String: Any]] else { return [] }
        return elements.compactMap { element in
            guard let tags = element["tags"] as? [String: String], let highway = tags["highway"],
                  let geometry = element["geometry"] as? [[String: Any]] else { return nil }
            let nodes = geometry.compactMap { node -> (lat: Double, lon: Double)? in
                guard let lat = (node["lat"] as? Double) ?? (node["lat"] as? NSNumber)?.doubleValue,
                      let lon = (node["lon"] as? Double) ?? (node["lon"] as? NSNumber)?.doubleValue else { return nil }
                return (lat, lon)
            }
            guard nodes.count >= 2 else { return nil }
            let found = limit(tags: tags)
            return LimitedRoad(highway: highway, limit: found?.limit, implicit: found?.implicit ?? false, nodes: nodes)
        }
    }
}
