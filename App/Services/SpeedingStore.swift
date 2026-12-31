import Foundation

/// Превышения скорости: итоги поездок по ограничениям OpenStreetMap и отметки Google во время навигации.
/// Хранится в файлах рядом с данными приложения, а не в базе поездок (схема базы не меняется).
final class SpeedingStore: ObservableObject {
    static let shared = SpeedingStore()

    /// Отметка навигатора Google: на сколько процентов превышено ограничение.
    struct GoogleMark: Codable, Equatable {
        var date: Date
        var percent: Double
    }

    /// Итоги по поездкам (ключ — uid поездки).
    @Published private(set) var results: [String: SpeedLimits.Stats] = [:]
    /// Поездки, которые сейчас считаются.
    @Published private(set) var busy: Set<String> = []
    /// Последняя ошибка запроса ограничений.
    @Published private(set) var problem: String?

    private(set) var google: [GoogleMark] = []
    private var lastGoogleAt = Date.distantPast
    private let resultsURL: URL
    private let googleURL: URL

    private static let servers = AppVariant.overpassServers([
        "https://overpass-api.de/api/interpreter",
        "https://overpass.private.coffee/api/interpreter",
        "https://overpass.kumi.systems/api/interpreter",
    ])

    private init() {
        let folder = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        resultsURL = folder.appendingPathComponent("speeding-results.json")
        googleURL = folder.appendingPathComponent("speeding-google.json")
        if let data = try? Data(contentsOf: resultsURL),
           let saved = try? JSONDecoder().decode([String: SpeedLimits.Stats].self, from: data) { results = saved }
        if let data = try? Data(contentsOf: googleURL),
           let saved = try? JSONDecoder().decode([GoogleMark].self, from: data) { google = saved }
    }

    // MARK: Google во время навигации

    /// Отметка не чаще раза в 2 секунды; 0 % (превышения нет) не пишется.
    func recordGoogle(percent: Double) {
        DispatchQueue.main.async {
            let now = Date()
            guard percent > 0, now.timeIntervalSince(self.lastGoogleAt) >= 2 else { return }
            self.lastGoogleAt = now
            self.google.append(GoogleMark(date: now, percent: percent))
            if self.google.count > 20_000 { self.google.removeFirst(self.google.count - 20_000) }
            if let data = try? JSONEncoder().encode(self.google) { try? data.write(to: self.googleURL, options: .atomic) }
        }
    }

    func googleMarks(from start: Date, to end: Date) -> [GoogleMark] {
        google.filter { $0.date >= start && $0.date <= end }
    }

    // MARK: OpenStreetMap после поездки

    /// Посчитать превышения поездки (один раз; повтор — только если ещё не посчитана).
    @MainActor
    func analyze(uid: String, track: [TripPoint], force: Bool = false) async {
        guard PrivacySettings.isEnabled(.speedLimits), !busy.contains(uid), force || results[uid] == nil,
              let query = SpeedLimits.overpassQuery(track: track) else { return }
        busy.insert(uid)
        defer { busy.remove(uid) }
        for server in Self.servers {
            guard let data = await Self.load(query, from: server) else { continue }
            let roads = SpeedLimits.roads(fromOverpass: data)
            results[uid] = SpeedLimits.analyze(track: track, roads: roads)
            problem = nil
            save()
            return
        }
        problem = "Не удалось получить ограничения из OpenStreetMap — нет связи или серверы заняты"
    }

    /// Итог по нескольким поездкам.
    func total(uids: [String]) -> SpeedLimits.Stats? {
        let found = uids.compactMap { results[$0] }
        guard !found.isEmpty else { return nil }
        var total = SpeedLimits.Stats()
        for stats in found { total.add(stats) }
        return total
    }

    /// Итог поездки, перенесённой с другого телефона.
    func importResult(_ stats: SpeedLimits.Stats, uid: String) {
        results[uid] = stats
        save()
    }

    func forget(uid: String) {
        results[uid] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(results) { try? data.write(to: resultsURL, options: .atomic) }
    }

    private static func load(_ query: String, from server: String) async -> Data? {
        guard let url = URL(string: server) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("PulseDrive/2.0 (personal iOS app)", forHTTPHeaderField: "User-Agent")
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        request.httpBody = ("data=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")).data(using: .utf8)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return data
    }
}
