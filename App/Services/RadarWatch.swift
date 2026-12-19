import Foundation
import Combine
import CoreLocation

/// Стационарная камера контроля скорости (данные OpenStreetMap).
struct SpeedCamera: Identifiable, Equatable {
    let id: Int
    let lat: Double
    let lon: Double
    /// Ограничение у камеры, если указано на карте.
    let limit: String?
}

/// Предупреждает о стационарных камерах контроля скорости впереди: плашкой и голосом.
/// Камеры берутся из OpenStreetMap (© участники OpenStreetMap) вокруг машины и обновляются по мере движения.
/// Мобильные радары и аварии показывает сам навигатор Google (сообщения водителей).
final class RadarWatch: ObservableObject {
    static let shared = RadarWatch()

    @Published private(set) var cameras: [SpeedCamera] = []
    /// «Камера через 350 м · 50» — пока камера впереди; nil — камер рядом нет.
    @Published private(set) var warning: String?

    private var watch: AnyCancellable?
    private var fetchedAt: CLLocation?
    private var fetching = false
    /// Когда о камере уже сказано вслух — чтобы не повторять.
    private var announced: [Int: Date] = [:]

    private init() {}

    /// Навигатор открыт — следим за камерами.
    func start() {
        guard watch == nil, PrivacySettings.isEnabled(.cameras) else { return }
        watch = CarTripService.shared.$liveCoordinate
            .receive(on: DispatchQueue.main)
            .sink { [weak self] coordinate in
                guard let coordinate else { return }
                self?.moved(to: coordinate)
            }
    }

    func stop() {
        watch = nil
        warning = nil
    }

    private func moved(to coordinate: CLLocationCoordinate2D) {
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        if !fetching, fetchedAt.map({ $0.distance(from: here) > 4000 }) ?? true {
            fetch(around: here)
        }
        check(from: here)
    }

    // MARK: Камеры из OpenStreetMap

    /// Общедоступные серверы Overpass бывают перегружены — пробуем по очереди.
    private static let servers = AppVariant.overpassServers([
        "https://overpass-api.de/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
        "https://maps.mail.ru/osm/tools/overpass/api/interpreter",
    ])
    private var lastTry = Date.distantPast

    private func fetch(around here: CLLocation) {
        // После неудачи повторяем не чаще раза в минуту.
        guard Date().timeIntervalSince(lastTry) > 60 else { return }
        lastTry = Date()
        fetching = true
        if cameras.isEmpty { loadSaved(near: here) }
        let query = String(format: "[out:json][timeout:15];node[\"highway\"=\"speed_camera\"](around:12000,%.5f,%.5f);out body;",
                           here.coordinate.latitude, here.coordinate.longitude)
        Task {
            var found: [SpeedCamera]?
            for server in Self.servers {
                found = await Self.load(query, from: server)
                if found != nil { break }
            }
            let result = found
            await MainActor.run {
                self.fetching = false
                // При неудаче оставляем прежний список и пробуем снова позже.
                guard let result else { return }
                self.cameras = result
                self.fetchedAt = here
                self.save(result, center: here)
            }
        }
    }

    private static func load(_ query: String, from server: String) async -> [SpeedCamera]? {
        guard let url = URL(string: server) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 20
        request.setValue("PulseDrive/1.5 (personal iOS app)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let elements = json["elements"] as? [[String: Any]] else { return nil }
        return elements.compactMap { element -> SpeedCamera? in
            guard let id = element["id"] as? Int, let lat = element["lat"] as? Double,
                  let lon = element["lon"] as? Double else { return nil }
            let tags = element["tags"] as? [String: Any]
            return SpeedCamera(id: id, lat: lat, lon: lon, limit: tags?["maxspeed"] as? String)
        }
    }

    // Последний удачный список хранится на телефоне: камеры известны и без связи с сервером.
    private func save(_ list: [SpeedCamera], center: CLLocation) {
        let rows = list.map { ["id": $0.id, "lat": $0.lat, "lon": $0.lon, "limit": $0.limit ?? ""] as [String: Any] }
        UserDefaults.standard.set(rows, forKey: "radar.cameras")
        UserDefaults.standard.set([center.coordinate.latitude, center.coordinate.longitude], forKey: "radar.center")
    }

    private func loadSaved(near here: CLLocation) {
        let defaults = UserDefaults.standard
        guard let center = defaults.array(forKey: "radar.center") as? [Double], center.count == 2,
              CLLocation(latitude: center[0], longitude: center[1]).distance(from: here) < 8000,
              let rows = defaults.array(forKey: "radar.cameras") as? [[String: Any]] else { return }
        cameras = rows.compactMap { row -> SpeedCamera? in
            guard let id = row["id"] as? Int, let lat = row["lat"] as? Double, let lon = row["lon"] as? Double else { return nil }
            let limit = row["limit"] as? String ?? ""
            return SpeedCamera(id: id, lat: lat, lon: lon, limit: limit.isEmpty ? nil : limit)
        }
    }

    // MARK: Предупреждение

    private func check(from here: CLLocation) {
        let service = CarTripService.shared
        let speed = service.liveSpeed ?? service.liveGPSSpeed ?? 0
        guard speed >= 10, let course = service.liveCourse else {
            warning = nil
            return
        }
        // Предупреждаем примерно за 25 секунд хода, но не ближе 400 м и не дальше 1200 м.
        let lookahead = max(400, min(1200, speed / 3.6 * 25))
        var nearest: (camera: SpeedCamera, meters: Double)?
        for camera in cameras {
            let meters = here.distance(from: CLLocation(latitude: camera.lat, longitude: camera.lon))
            guard meters <= lookahead, meters < nearest?.meters ?? .infinity else { continue }
            // Только камеры по ходу движения: в секторе ±30° от курса.
            let bearing = Self.bearing(from: here.coordinate, toLat: camera.lat, lon: camera.lon)
            let off = abs((bearing - course + 540).truncatingRemainder(dividingBy: 360) - 180)
            guard off <= 30 || meters < 60 else { continue }
            nearest = (camera, meters)
        }
        guard let nearest else {
            warning = nil
            return
        }
        let rounded = max(50, Int((nearest.meters / 50).rounded()) * 50)
        var text = "Камера через \(rounded) м"
        if let limit = nearest.camera.limit { text += " · \(limit)" }
        warning = text
        let last = announced[nearest.camera.id] ?? .distantPast
        if Date().timeIntervalSince(last) > 300 {
            announced[nearest.camera.id] = Date()
            var phrase = "Впереди камера контроля скорости, через \(rounded) метров"
            if let limit = nearest.camera.limit, Int(limit) != nil { phrase += ". Ограничение \(limit)" }
            Speaker.shared.say(phrase, cloud: false)
        }
    }

    private static func bearing(from: CLLocationCoordinate2D, toLat: Double, lon toLon: Double) -> Double {
        let lat1 = from.latitude * .pi / 180, lat2 = toLat * .pi / 180
        let delta = (toLon - from.longitude) * .pi / 180
        let y = sin(delta) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(delta)
        return (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
    }
}
