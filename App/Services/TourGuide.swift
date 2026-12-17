import Foundation
import CoreLocation

/// Гид: по нажатию рассказывает вслух об интересных местах рядом с машиной —
/// культурных, природных, инженерных, исторических.
/// Места — из Википедии (pl, ru, en) и OpenStreetMap рядом; Claude уточняет их веб-поиском и рассказывает по-русски.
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
        if speaking {
            Speaker.shared.stop()
            AudioCoordinator.shared.stopped(.guide)
        }
        show(nil)
    }

    /// Найти интересное рядом и рассказать.
    func tell() {
        guard phase == .idle else { return }
        guard PrivacySettings.isEnabled(.onlineGuide) else {
            return show("Онлайн-гид выключен: «Авто» → «Конфиденциальность»", error: true)
        }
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
                fail("Не удалось получить рассказ: " + ClaudeAPIError.describe(error))
            }
        }
    }

    // MARK: Места рядом (Википедия на трёх языках + OpenStreetMap)

    /// Всё, что удалось собрать: Википедии и карта опрашиваются параллельно, отказ одной не мешает остальным.
    private static func sights(near: CLLocationCoordinate2D, course: Double?) async throws -> [Sight] {
        async let polish = try? wikiSights(lang: "pl", near: near, course: course, rounds: 3)
        async let russian = try? wikiSights(lang: "ru", near: near, course: course, rounds: 1)
        async let english = try? wikiSights(lang: "en", near: near, course: course, rounds: 1)
        async let osm = try? mapSights(near: near, course: course)
        let lists = await [polish, russian, english, osm]
        if lists.allSatisfy({ $0 == nil }) { throw URLError(.notConnectedToInternet) }
        var result: [Sight] = []
        for sight in lists.compactMap({ $0 }).joined() {
            // Один и тот же объект из разных источников склеиваем: близко и похоже по названию.
            if let index = result.firstIndex(where: { abs($0.meters - sight.meters) < 150 && same($0.title, sight.title) }) {
                if result[index].text.count < 900, !sight.text.isEmpty {
                    result[index].text += " | " + sight.text
                }
                if result[index].note.isEmpty { result[index].note = sight.note }
            } else {
                result.append(sight)
            }
        }
        return result.sorted { $0.meters < $1.meters }
    }

    private static func same(_ a: String, _ b: String) -> Bool {
        let x = a.lowercased(), y = b.lowercased()
        return x == y || x.contains(y) || y.contains(x)
    }

    private static func wikiSights(lang: String, near: CLLocationCoordinate2D, course: Double?, rounds: Int) async throws -> [Sight] {
        var pages: [Int: [String: Any]] = [:]
        var extra: [String: String] = [:]
        // Начало статьи отдают по 20 штук за запрос — добираем продолжением.
        for _ in 0..<rounds {
            var components = URLComponents(string: "https://\(lang).wikipedia.org/w/api.php")!
            var items: [String: String] = [
                "action": "query", "format": "json",
                "generator": "geosearch",
                "ggscoord": String(format: "%.5f|%.5f", near.latitude, near.longitude),
                "ggsradius": "10000", "ggslimit": "50",
                "prop": "coordinates|description|extracts",
                "exintro": "1", "explaintext": "1", "exsentences": "4", "exlimit": "20", "colimit": "50",
            ]
            items.merge(extra) { _, new in new }
            components.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
            var request = URLRequest(url: components.url!)
            request.timeoutInterval = 10
            request.setValue("PulseDrive/1.7 (personal iOS app)", forHTTPHeaderField: "User-Agent")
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
            let text = String((page["extract"] as? String ?? "").prefix(600))
            return Sight(title: title, note: page["description"] as? String ?? "", text: text, meters: meters,
                         direction: direction(from: near, toLat: lat, lon: lon, course: course))
        }
    }

    /// Достопримечательности с карты OpenStreetMap: руины, смотровые, пещеры, вершины, мосты — даже без статьи.
    private static func mapSights(near: CLLocationCoordinate2D, course: Double?) async throws -> [Sight] {
        let around = String(format: "around:6000,%.5f,%.5f", near.latitude, near.longitude)
        let query = """
        [out:json][timeout:12];
        (
          nwr[historic~"castle|ruins|monument|memorial|fort|archaeological_site|battlefield|manor|church|city_gate|tower"][name](\(around));
          nwr[tourism~"attraction|viewpoint|museum"][name](\(around));
          nwr[natural~"peak|cave_entrance|waterfall|rock|spring"][name](\(around));
          nwr[man_made~"bridge|tower|windmill|watermill|lighthouse|mineshaft|adit"][name](\(around));
          nwr[bridge][name][highway!~"."](\(around));
        );
        out center tags 120;
        """
        let servers = ["https://overpass-api.de/api/interpreter", "https://overpass.private.coffee/api/interpreter"]
        var lastError: Error = URLError(.badServerResponse)
        for server in servers {
            do {
                var request = URLRequest(url: URL(string: server)!)
                request.httpMethod = "POST"
                request.timeoutInterval = 14
                request.setValue("PulseDrive/1.7 (personal iOS app)", forHTTPHeaderField: "User-Agent")
                request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                let encoded = query.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
                request.httpBody = Data(("data=" + encoded).utf8)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let elements = json["elements"] as? [[String: Any]] else { continue }
                let here = CLLocation(latitude: near.latitude, longitude: near.longitude)
                return elements.compactMap { element -> Sight? in
                    let tags = element["tags"] as? [String: String] ?? [:]
                    let center = element["center"] as? [String: Double]
                    guard let name = tags["name"],
                          let lat = element["lat"] as? Double ?? center?["lat"],
                          let lon = element["lon"] as? Double ?? center?["lon"] else { return nil }
                    let kind = ["historic", "tourism", "natural", "man_made", "bridge", "heritage", "start_date",
                                "ele", "description", "inscription", "architect", "denomination"]
                        .compactMap { key in tags[key].map { "\(key)=\($0)" } }
                        .joined(separator: ", ")
                    let meters = here.distance(from: CLLocation(latitude: lat, longitude: lon))
                    return Sight(title: name, note: "карта OSM: " + kind, text: "", meters: meters,
                                 direction: direction(from: near, toLat: lat, lon: lon, course: course))
                }
            } catch {
                lastError = error
            }
        }
        throw lastError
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
        // Lab: годы и числа — словами в нужном падеже: синтезатор (особенно голос iPhone) путает окончания.
        let numbersRule = AppVariant.newInterface
            ? "годы, числа, века и единицы пиши словами в нужном падеже («в тысяча шестьсот пятьдесят пятом году», «двадцать километров», «восемнадцатый век»), без цифр и римских чисел."
            : "годы и числа пиши так, чтобы их было удобно слушать."
        let system = """
        Ты — гид в машине. Водитель едет по Польше и просит рассказать об интересном рядом. \
        Тебе дают объекты рядом с машиной из Википедии (польской, русской, английской) и с карты OpenStreetMap: \
        название, описание, начало статьи, расстояние и направление относительно движения.
        Выбери два-три самых интересных культурных, природных, инженерных или исторических объекта: \
        памятники, замки, форты, храмы с историей, мосты, заводы, шахты, заповедники, места событий. \
        Не бери жилые районы, приходы, обычные улицы, больницы и организации, если в них нет ничего примечательного. \
        При прочих равных предпочитай то, что впереди или сбоку по ходу движения и ближе.
        Расскажи о них по-русски, живо и содержательно, как хороший экскурсовод: история, люди, события, \
        необычные детали, легенды (называя их легендами), — всего 170–260 слов. Текст будет прочитан вслух \
        синтезатором речи: без списков, скобок, кавычек-ёлочек, сокращений, ссылок и разметки; \(numbersRule) Называй, где объект: «слева примерно в километре», «впереди через два километра». \
        Польские названия пиши русскими буквами, как их произносят.
        Точность важнее красоты. Факты бери из данных, из веб-поиска, если он доступен (поищи подробности о выбранных \
        объектах, одним-двумя запросами), и из собственных знаний — только то, в чём уверен, особенно даты, имена и числа. \
        Если не уверен в детали, просто не упоминай её. Ничего не выдумывай и не путай объекты с похожими названиями.
        Если ничего примечательного нет, скажи об этом одной фразой.
        Формат ответа строго такой: сначала только текст рассказа, затем отдельной строкой ===, \
        затем названия выбранных объектов через точку с запятой, в точности как в списке.
        Уже рассказано раньше, не повторяй: \(told.isEmpty ? "ничего" : told.joined(separator: "; ")).
        """
        let list = sights.prefix(70).map { sight -> String in
            let distance = sight.meters >= 1000
                ? String(format: "%.1f км", sight.meters / 1000) : "\(Int(sight.meters / 50) * 50 + 50) м"
            var line = "• \(sight.title) — \(distance), \(sight.direction)"
            if !sight.note.isEmpty { line += ". \(sight.note)" }
            if !sight.text.isEmpty { line += ". \(sight.text)" }
            return line
        }
        .joined(separator: "\n")
        let text: String
        do {
            text = try await ClaudeAPI.callText(model: model, system: system, user: list,
                                                maxTokens: 1800, timeout: 75, webSearches: 3)
        } catch ClaudeAPIError.server(let status, _) where status == 400 {
            // Веб-поиск не включён для ключа — рассказываем по данным и знаниям.
            text = try await ClaudeAPI.callText(model: model, system: system, user: list,
                                                maxTokens: 1500, timeout: 60, webSearches: 0)
        }
        let parts = text.components(separatedBy: "===")
        let story = (parts.first ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let titles = parts.count > 1
            ? parts[1].split(separator: ";").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            : []
        return (story, titles)
    }

    // MARK: Речь

    private func speak(_ story: String, titles: [String]) {
        // Ролик не должен говорить одновременно с гидом. В Lab он продолжится после рассказа.
        if AudioCoordinator.shared.isActive {
            AudioCoordinator.shared.began(.guide)
        } else {
            YouTubeBrowser.shared.pause()
        }
        phase = .speaking
        show(titles.isEmpty ? "Рассказываю…" : "Рассказываю: " + titles.joined(separator: ", "), keep: true)
        Speaker.shared.say(story) { [weak self] in
            Task { @MainActor in
                guard let self, self.phase == .speaking else { return }
                self.phase = .idle
                self.show(nil)
                AudioCoordinator.shared.ended(.guide)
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
