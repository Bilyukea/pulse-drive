import Foundation
import CoreLocation

/// Гид: по нажатию рассказывает вслух об интересных местах рядом с машиной —
/// культурных, природных, инженерных, исторических.
/// Места и факты берутся из польской Википедии (статьи с координатами рядом), рассказ по-русски составляет Claude.
@MainActor
final class TourGuide: ObservableObject {
    static let shared = TourGuide()

    enum Phase: Equatable {
        case idle
        case searching
        case speaking
    }

    @Published private(set) var phase: Phase = .idle
    /// О чём идёт рассказ или что пошло не так.
    @Published private(set) var message: String?
    @Published private(set) var isError = false

    /// Модель для рассказа: здесь важнее связный текст, чем скорость.
    private static let model = "claude-sonnet-5-5"
    /// О чём уже рассказано за этот запуск приложения — не повторяемся.
    private var told: [String] = []
    private var clearTask: Task<Void, Never>?

    private struct Sight {
        var title: String
        var note: String
        var text: String
        var meters: Double
        var direction: String
    }

    private init() {}

    func toggle() {
        phase == .idle ? tell() : stop()
    }

    func stop() {
        let speaking = phase == .speaking
        phase = .idle
        if speaking { Speaker.shared.stop() }
        show(nil)
    }

    /// Найти интересное рядом и рассказать.
    func tell() {
        guard phase == .idle else { return }
        guard ClaudeAPI.isAvailable else {
            return show("Для рассказа нужен ключ Claude", error: true)
        }
        phase = .searching
        show("Ищу интересное рядом…", keep: true)
        Task {
            let service = CarTripService.shared
            service.startMonitoring()
            for _ in 0..<16 where service.liveCoordinate == nil {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            let coordinate = service.liveCoordinate
            let course = service.liveCourse
            service.stopMonitoring()
            guard phase == .searching else { return }
            guard let coordinate else { return fail("Нет геопозиции — не знаю, что рядом") }
            do {
                let sights = try await Self.sights(near: coordinate, course: course)
                    .filter { !told.contains($0.title) }
                guard phase == .searching else { return }
                guard !sights.isEmpty else { return fail("Рядом нет ничего, о чём ещё не рассказано") }
                let (story, titles) = try await Self.story(about: sights, told: told)
                guard phase == .searching else { return }
                guard !story.isEmpty else { return fail("Рассказ не получился — попробуйте ещё раз") }
                told.append(contentsOf: titles)
                speak(story, titles: titles)
            } catch {
                guard phase == .searching else { return }
                fail("Не удалось получить рассказ — проверьте связь")
            }
        }
    }

    // MARK: Места рядом (Википедия)

    private static func sights(near: CLLocationCoordinate2D, course: Double?) async throws -> [Sight] {
        var pages: [Int: [String: Any]] = [:]
        var extra: [String: String] = [:]
        // Начало статьи отдают по 20 штук за запрос — добираем продолжением.
        for _ in 0..<3 {
            var components = URLComponents(string: "https://pl.wikipedia.org/w/api.php")!
            var items: [String: String] = [
                "action": "query", "format": "json",
                "generator": "geosearch",
                "ggscoord": String(format: "%.5f|%.5f", near.latitude, near.longitude),
                "ggsradius": "10000", "ggslimit": "50",
                "prop": "coordinates|description|extracts",
                "exintro": "1", "explaintext": "1", "exsentences": "3", "exlimit": "20", "colimit": "50",
            ]
            items.merge(extra) { _, new in new }
            components.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 10
            request.setValue("PulseDrive/1.4 (personal iOS app)", forHTTPHeaderField: "User-Agent")
            let (data, _) = try await URLSession.shared.data(for: request)
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { break }
            let found = (json["query"] as? [String: Any])?["pages"] as? [String: [String: Any]] ?? [:]
            for page in found.values {
                guard let id = page["pageid"] as? Int else { continue }
                pages[id, default: [:]].merge(page) { old, new in
                    // Не затираем уже полученный текст пустым.
                    (new as? String)?.isEmpty == true ? old : new
                }
            }
            guard let next = json["continue"] as? [String: Any], next["excontinue"] != nil else { break }
            extra = next.reduce(into: [:]) { $0[$1.key] = "\($1.value)" }
        }

        let here = CLLocation(latitude: near.latitude, longitude: near.longitude)
        return pages.values.compactMap { page -> Sight? in
            guard let title = page["title"] as? String,
                  let point = (page["coordinates"] as? [[String: Any]])?.first,
                  let lat = point["lat"] as? Double, let lon = point["lon"] as? Double else { return nil }
            let meters = here.distance(from: CLLocation(latitude: lat, longitude: lon))
            let text = String((page["extract"] as? String ?? "").prefix(500))
            return Sight(title: title, note: page["description"] as? String ?? "", text: text, meters: meters,
                         direction: direction(from: near, toLat: lat, lon: lon, course: course))
        }
        .sorted { $0.meters < $1.meters }
    }

    /// «впереди», «слева»… относительно движения; без курса — по сторонам света.
    private static func direction(from: CLLocationCoordinate2D, toLat: Double, lon toLon: Double, course: Double?) -> String {
        let lat1 = from.latitude * .pi / 180, lat2 = toLat * .pi / 180
        let delta = (toLon - from.longitude) * .pi / 180
        let y = sin(delta) * cos(lat2)
        let x = cos(lat1) * sin(lat2) - sin(lat1) * cos(lat2) * cos(delta)
        let bearing = (atan2(y, x) * 180 / .pi + 360).truncatingRemainder(dividingBy: 360)
        if let course {
            let relative = (bearing - course + 360).truncatingRemainder(dividingBy: 360)
            switch relative {
            case 30..<150: return "справа"
            case 150..<210: return "позади"
            case 210..<330: return "слева"
            default: return "впереди"
            }
        }
        let names = ["к северу", "к северо-востоку", "к востоку", "к юго-востоку",
                     "к югу", "к юго-западу", "к западу", "к северо-западу"]
        return names[Int((bearing + 22.5) / 45) % 8]
    }

    // MARK: Рассказ (Claude)

    private static func story(about sights: [Sight], told: [String]) async throws -> (String, [String]) {
        let system = """
        Ты — гид в машине. Водитель едет по Польше и просит рассказать об интересном рядом. \
        Тебе дают объекты из польской Википедии рядом с машиной: название, краткое описание, начало статьи, \
        расстояние и направление относительно движения.
        Выбери два-три самых интересных культурных, природных, инженерных или исторических объекта: \
        памятники, замки, форты, храмы с историей, мосты, заводы, шахты, заповедники, места событий. \
        Не бери жилые районы, приходы, обычные улицы, больницы и организации, если в них нет ничего примечательного. \
        При прочих равных предпочитай то, что впереди или сбоку по ходу движения и ближе.
        Расскажи о них по-русски, живо, как хороший экскурсовод, — всего 120–180 слов. Текст будет прочитан вслух \
        синтезатором речи: без списков, скобок, кавычек-ёлочек, сокращений и разметки; годы и числа пиши так, \
        чтобы их было удобно слушать. Называй, где объект: «слева примерно в километре», «впереди через два километра». \
        Польские названия пиши русскими буквами, как их произносят.
        Опирайся на данные статей. Известные тебе факты добавляй, только если уверен в них; ничего не выдумывай. \
        Если ничего примечательного нет, скажи об этом одной фразой, а titles оставь пустым.
        В titles верни названия выбранных объектов в точности как в списке.
        Уже рассказано раньше, не повторяй: \(told.isEmpty ? "ничего" : told.joined(separator: "; ")).
        """
        let list = sights.prefix(50).map { sight -> String in
            let distance = sight.meters >= 1000
                ? String(format: "%.1f км", sight.meters / 1000) : "\(Int(sight.meters / 50) * 50 + 50) м"
            var line = "• \(sight.title) — \(distance), \(sight.direction)"
            if !sight.note.isEmpty { line += ". \(sight.note)" }
            if !sight.text.isEmpty { line += ". \(sight.text)" }
            return line
        }
        .joined(separator: "\n")
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "story": ["type": "string"],
                "titles": ["type": "array", "items": ["type": "string"]],
            ],
            "required": ["story", "titles"],
        ]
        let input = try await ClaudeAPI.callTool(
            model: model, system: system, user: list, tool: "story",
            description: "Рассказ гида об интересных местах рядом", schema: schema, maxTokens: 900, timeout: 30)
        let story = (input["story"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return (story, input["titles"] as? [String] ?? [])
    }

    // MARK: Речь

    private func speak(_ story: String, titles: [String]) {
        // Ролик не должен говорить одновременно с гидом.
        YouTubeBrowser.shared.pause()
        phase = .speaking
        show(titles.isEmpty ? "Рассказываю…" : "Рассказываю: " + titles.joined(separator: ", "), keep: true)
        Speaker.shared.say(story) { [weak self] in
            Task { @MainActor in
                guard let self, self.phase == .speaking else { return }
                self.phase = .idle
                self.show(nil)
            }
        }
    }

    private func fail(_ text: String) {
        phase = .idle
        show(text, error: true)
    }

    private func show(_ text: String?, error: Bool = false, keep: Bool = false) {
        message = text
        isError = error
        clearTask?.cancel()
        guard text != nil, !keep else { return }
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }
}
