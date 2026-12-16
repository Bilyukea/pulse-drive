import Foundation
import Combine
import SwiftData
import CoreLocation

/// Ключ Claude (Anthropic) из Info.plist — подставляется при сборке из секретов Codemagic (группа google).
enum ClaudeAPI {
    static var apiKey: String {
        let key = (Bundle.main.object(forInfoDictionaryKey: "AnthropicApiKey") as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return key.hasPrefix("$(") ? "" : key
    }

    static var isAvailable: Bool { !apiKey.isEmpty }

    /// Быстрая и дешёвая модель: на разбор одной фразы — доли цента.
    static let model = "claude-haiku-5-5"
}

/// Что сказал водитель, в виде команды.
struct VoiceCommand: Decodable, Equatable {
    enum Action: String, Decodable {
        case navigate
        case stopNavigation = "stop_navigation"
        case youtube
        case closeVideo = "close_video"
        case saveParking = "save_parking"
        case toParking = "to_parking"
        case unknown
    }

    var action: Action
    /// Для navigate: "home", "work", точное имя сохранённого места или запрос для поиска на карте.
    var destination: String?
    /// Для youtube: что искать.
    var query: String?
    /// Короткий ответ водителю.
    var reply: String?
}

/// Разбор фразы: Claude, а без ключа или сети — простые правила на устройстве.
enum CommandParser {
    /// `polish` — та же фраза, распознанная польским распознавателем (для названий улиц и мест).
    static func parse(_ text: String, polish: String = "", savedPlaces: [String], navigating: Bool,
                      near: CLLocationCoordinate2D? = nil) async -> (VoiceCommand, viaClaude: Bool) {
        if ClaudeAPI.isAvailable,
           let command = try? await askClaude(text, polish: polish, savedPlaces: savedPlaces,
                                              navigating: navigating, near: near) {
            return (command, true)
        }
        return (local(text), false)
    }

    /// Поисковый запрос места из фразы — для голосового поиска в «Местах». nil — оставить как распознано.
    static func placeQuery(_ text: String, polish: String, near: CLLocationCoordinate2D?) async -> String? {
        guard ClaudeAPI.isAvailable,
              let command = try? await askClaude(text, polish: polish, savedPlaces: [], navigating: false, near: near),
              command.action == .navigate,
              let destination = command.destination?.trimmingCharacters(in: .whitespaces),
              !destination.isEmpty, destination != "home", destination != "work" else { return nil }
        return destination
    }

    // MARK: Claude

    private static func askClaude(_ text: String, polish: String, savedPlaces: [String], navigating: Bool,
                                  near: CLLocationCoordinate2D?) async throws -> VoiceCommand {
        let places = savedPlaces.isEmpty ? "нет" : savedPlaces.map { "«\($0)»" }.joined(separator: ", ")
        let position = near.map { String(format: "Водитель сейчас около координат %.4f, %.4f.", $0.latitude, $0.longitude) } ?? ""
        let heard = polish.isEmpty
            ? text
            : "Русский распознаватель: «\(text)»\nПольский распознаватель: «\(polish)»"
        let system = """
        Ты разбираешь голосовые команды водителя в автомобильном приложении Pulse Drive (Польша, язык обычно русский, \
        названия мест бывают польскими). Текст получен распознаванием речи и может содержать ошибки — восстанавливай смысл.
        Одну и ту же фразу могут прислать в двух расшифровках — русским и польским распознавателем. Смысл команды \
        бери из русской, а названия улиц, мест и адреса — из польской, в польском написании: русский распознаватель \
        подгоняет их под русские слова (например, «Бронницкая 74» вместо «Prądnicka 74»). Если обе расшифровки \
        искажены, восстанови название по настоящим улицам и местам рядом с водителем. Номер дома сохраняй.
        \(position)
        Сохранённые места пользователя: \(places).
        Навигация сейчас \(navigating ? "идёт" : "не запущена").
        Действия:
        - navigate — проложить маршрут. destination: "home" для дома, "work" для работы, точное имя сохранённого места, \
        если речь о нём, иначе короткий запрос для поиска на карте (название и, если сказан, город; без слов «поехали», «ближайший»).
        - stop_navigation — закончить или отменить маршрут.
        - youtube — включить видео или музыку на YouTube; query — что искать (пусто, если просто открыть).
        - close_video — закрыть видео.
        - save_parking — запомнить, где оставлена машина.
        - to_parking — маршрут к оставленной машине.
        - unknown — всё остальное.
        reply — очень короткое подтверждение по-русски («Едем домой», «Ищу Orlen»).
        """
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["navigate", "stop_navigation", "youtube", "close_video",
                                                      "save_parking", "to_parking", "unknown"]],
                "destination": ["type": "string"],
                "query": ["type": "string"],
                "reply": ["type": "string"],
            ],
            "required": ["action", "reply"],
        ]
        let body: [String: Any] = [
            "model": ClaudeAPI.model,
            "max_tokens": 300,
            "system": system,
            "tools": [["name": "command", "description": "Команда водителя", "input_schema": schema]],
            "tool_choice": ["type": "tool", "name": "command"],
            "messages": [["role": "user", "content": heard]],
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 8
        request.setValue(ClaudeAPI.apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }

        struct Reply: Decodable {
            struct Block: Decodable {
                var type: String
                var input: VoiceCommand?
            }
            var content: [Block]
        }
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let command = reply.content.first(where: { $0.type == "tool_use" })?.input else {
            throw URLError(.cannotParseResponse)
        }
        return command
    }

    // MARK: Без Claude

    static func local(_ text: String) -> VoiceCommand {
        let t = text.lowercased()
        func has(_ words: [String]) -> Bool { words.contains(where: t.contains) }

        if has(["парковк", "машин"]) && has(["запомни", "сохрани", "оставил"]) {
            return VoiceCommand(action: .saveParking, reply: "Запоминаю парковку")
        }
        if has(["к машине", "где машина", "к парковке", "где я оставил"]) {
            return VoiceCommand(action: .toParking, reply: "Едем к машине")
        }
        if has(["закрой видео", "выключи видео", "закрой ютуб", "выключи ютуб"]) {
            return VoiceCommand(action: .closeVideo, reply: "Закрываю видео")
        }
        if has(["ютуб", "youtube", "видео"]) {
            var query = t
            for word in ["включи", "открой", "поставь", "на ютубе", "в ютубе", "ютуб", "youtube", "видео"] {
                query = query.replacingOccurrences(of: word, with: "")
            }
            query = query.trimmingCharacters(in: .whitespaces)
            return VoiceCommand(action: .youtube, query: query.isEmpty ? nil : query, reply: "Открываю YouTube")
        }
        if has(["стоп", "закончи навигацию", "отмени маршрут", "отмена маршрута", "заверши маршрут"]) {
            return VoiceCommand(action: .stopNavigation, reply: "Навигация закончена")
        }
        return VoiceCommand(action: .navigate, destination: text, reply: "Ищу «\(text)»")
    }
}

/// Голосовой помощник: слушает фразу на устройстве, разбирает её через Claude и выполняет.
/// Siri нужна только как кнопка запуска (команда «Слушай Pulse Drive» или кнопка действия).
@MainActor
final class VoiceCommander: ObservableObject {
    static let shared = VoiceCommander()

    enum Phase: Equatable {
        case idle
        case listening
        case thinking(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var message: String?
    @Published private(set) var isError = false

    let voice = VoiceSearch()
    private var relay: AnyCancellable?
    private var clearTask: Task<Void, Never>?

    private init() {
        // Распознанный на лету текст тоже показываем.
        relay = voice.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
    }

    var transcript: String { voice.transcript }
    var isListening: Bool { voice.isListening }

    /// Начать слушать; `delay` — дать приложению открыться, если запуск из Siri или кнопки действия.
    func listen(after delay: TimeInterval = 0) {
        guard !voice.isListening else { return }
        Task {
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            show(nil)
            phase = .listening
            voice.start(hints: placeNames()) { [weak self] text in
                Task { @MainActor in await self?.handle(text, polish: self?.voice.polishTranscript ?? "") }
            }
            // Если фраза не прозвучала или нет доступа — возвращаемся в покой.
            try? await Task.sleep(nanoseconds: 300_000_000)
            if !voice.isListening, phase == .listening {
                phase = .idle
                if let problem = voice.problem { show(problem, error: true) }
            }
        }
    }

    func stop() {
        voice.stop()
        if phase == .listening { phase = .idle }
    }

    func toggle() { voice.isListening ? stop() : listen() }

    // MARK: Выполнение

    private func handle(_ text: String, polish: String) async {
        phase = .thinking(text)
        let router = AppRouter.shared
        let (command, viaClaude) = await CommandParser.parse(
            text, polish: polish, savedPlaces: placeNames(), navigating: router.navTarget != nil,
            near: CarTripService.shared.liveCoordinate)
        phase = .idle
        let suffix = viaClaude || !ClaudeAPI.isAvailable ? "" : " (Claude недоступен, простой разбор)"

        switch command.action {
        case .navigate:
            let destination = command.destination?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !destination.isEmpty else { return show("Не поняла, куда ехать: «\(text)»", error: true) }
            let category = destination == "home" ? "home" : (destination == "work" ? "work" : nil)
            guard let found = await PlaceResolver.resolve(destination, near: CarTripService.shared.liveCoordinate,
                                                          category: category, keywords: !viaClaude) else {
                return show(category == "home" ? "Дом не сохранён — добавьте место с категорией «Дом»"
                            : category == "work" ? "Работа не сохранена — добавьте место с категорией «Работа»"
                            : "Не нашла «\(destination)»", error: true)
            }
            router.navigate(name: found.name, lat: found.lat, lon: found.lon)
            show("Едем: \(found.name)" + suffix)

        case .stopNavigation:
            guard router.navTarget != nil else { return show("Навигация и так не запущена") }
            router.navTarget = nil
            show((command.reply ?? "Навигация закончена") + suffix)

        case .youtube:
            guard router.navTarget != nil else {
                return show("YouTube открывается в навигаторе — сначала проложите маршрут", error: true)
            }
            router.videoRequest = VideoRequest(query: command.query)
            show((command.reply ?? "Открываю YouTube") + suffix)

        case .closeVideo:
            router.videoRequest = VideoRequest(query: nil, close: true)
            show((command.reply ?? "Закрываю видео") + suffix)

        case .saveParking:
            let service = CarTripService.shared
            service.startMonitoring()
            for _ in 0..<20 where service.liveCoordinate == nil {
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
            defer { service.stopMonitoring() }
            guard service.liveCoordinate != nil else { return show("Нет геопозиции — парковку не запомнила", error: true) }
            service.saveParkingHere()
            show("Парковка запомнена" + suffix)

        case .toParking:
            let context = MainStore.shared.container.mainContext
            var descriptor = FetchDescriptor<ParkingSpot>(sortBy: [SortDescriptor(\.date, order: .reverse)])
            descriptor.fetchLimit = 1
            guard let spot = try? context.fetch(descriptor).first else {
                return show("Парковка ещё не записана", error: true)
            }
            router.navigate(name: "Машина", lat: spot.lat, lon: spot.lon)
            show("Едем к машине" + suffix)

        case .unknown:
            show("Не поняла: «\(text)»", error: true)
        }
    }

    private func placeNames() -> [String] {
        let context = MainStore.shared.container.mainContext
        return ((try? context.fetch(FetchDescriptor<SavedPlace>())) ?? []).map(\.name)
    }

    private func show(_ text: String?, error: Bool = false) {
        message = text
        isError = error
        clearTask?.cancel()
        guard text != nil else { return }
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled else { return }
            self?.message = nil
        }
    }
}

/// Просьба к навигатору открыть или закрыть видео.
struct VideoRequest: Equatable {
    let id = UUID()
    var query: String?
    var close = false
}
