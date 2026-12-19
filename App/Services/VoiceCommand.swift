import Foundation
import Combine
import SwiftData
import CoreLocation

/// Ключ Claude (Anthropic) из Info.plist — подставляется при сборке из секретов Codemagic (группа google).
enum ClaudeAPI {
    static var apiKey: String {
        let key = (Bundle.main.object(forInfoDictionaryKey: "AnthropicApiKey") as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        // В Lab ключ Claude не используется, даже если попал в сборку.
        guard AppVariant.allowsClaude else { return "" }
        return key.hasPrefix("$(") ? "" : key
    }

    static var isAvailable: Bool { !apiKey.isEmpty }

    /// Быстрая и дешёвая модель: на разбор одной фразы — доли цента.
    static let model = "claude-haiku-5-5"

    /// Запрос к Claude с обязательным вызовом одного «инструмента»: ответ приходит готовой структурой.
    static func callTool(model: String, system: String, user: String, history: [[String: String]] = [],
                         tool: String, description: String, schema: [String: Any],
                         maxTokens: Int, timeout: TimeInterval) async throws -> [String: Any] {
        let body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "tools": [["name": tool, "description": description, "input_schema": schema]],
            "tool_choice": ["type": "tool", "name": tool],
            "messages": history + [["role": "user", "content": user]],
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(data, response)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]],
              let input = content.first(where: { $0["type"] as? String == "tool_use" })?["input"] as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        return input
    }

    /// Обычный текстовый ответ; `webSearches` > 0 — Claude может сам поискать в интернете (серверный инструмент Anthropic).
    static func callText(model: String, system: String, user: String,
                         maxTokens: Int, timeout: TimeInterval, webSearches: Int = 0) async throws -> String {
        var body: [String: Any] = [
            "model": model,
            "max_tokens": maxTokens,
            "system": system,
            "messages": [["role": "user", "content": user]],
        ]
        if webSearches > 0 {
            body["tools"] = [["type": "web_search_20250305", "name": "web_search", "max_uses": webSearches]]
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        try check(data, response)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let content = json["content"] as? [[String: Any]] else {
            throw URLError(.cannotParseResponse)
        }
        // После поиска текст приходит кусками (с цитатами) — склеиваем.
        let text = content.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
        if text.isEmpty { throw URLError(.cannotParseResponse) }
        return text
    }

    private static func check(_ data: Data, _ response: URLResponse) throws {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 200 else { return }
        let message = ((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
        throw ClaudeAPIError.server(status: status, message: message ?? "")
    }
}

enum ClaudeAPIError: Error {
    case server(status: Int, message: String)

    /// Понятная причина для водителя.
    static func describe(_ error: Error) -> String {
        if case let .server(status, message)? = error as? ClaudeAPIError {
            switch status {
            case 401: return "ключ Claude не принят"
            case 429: return "слишком много запросов, попробуйте через минуту"
            case 529, 503: return "Claude перегружен, попробуйте позже"
            default: return "ошибка Claude \(status)" + (message.isEmpty ? "" : ": " + String(message.prefix(80)))
            }
        }
        if let url = error as? URLError {
            switch url.code {
            case .timedOut: return "долго нет ответа"
            case .notConnectedToInternet, .networkConnectionLost: return "нет связи"
            default: return "сеть (\(url.code.rawValue))"
            }
        }
        return error.localizedDescription
    }
}

/// Что сказал водитель, в виде команды.
struct VoiceCommand: Decodable, Equatable {
    enum Action: String, Decodable {
        case navigate
        case addStop = "add_stop"
        case stopNavigation = "stop_navigation"
        case youtube
        case closeVideo = "close_video"
        case saveParking = "save_parking"
        case toParking = "to_parking"
        case guide
        case quiet
        case chat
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
                      near: CLLocationCoordinate2D? = nil,
                      history: [[String: String]] = []) async -> (VoiceCommand, viaClaude: Bool) {
        if ClaudeAPI.isAvailable, PrivacySettings.isEnabled(.cloudVoice),
           let command = try? await askClaude(text, polish: polish, savedPlaces: savedPlaces,
                                              navigating: navigating, near: near, history: history) {
            return (command, true)
        }
        return (local(text), false)
    }

    /// Поисковый запрос места из фразы — для голосового поиска в «Местах». nil — оставить как распознано.
    static func placeQuery(_ text: String, polish: String, near: CLLocationCoordinate2D?) async -> String? {
        guard ClaudeAPI.isAvailable, PrivacySettings.isEnabled(.cloudVoice),
              let command = try? await askClaude(text, polish: polish, savedPlaces: [], navigating: false, near: near),
              command.action == .navigate,
              let destination = command.destination?.trimmingCharacters(in: .whitespaces),
              !destination.isEmpty, destination != "home", destination != "work" else { return nil }
        return destination
    }

    // MARK: Claude

    private static func askClaude(_ text: String, polish: String, savedPlaces: [String], navigating: Bool,
                                  near: CLLocationCoordinate2D?,
                                  history: [[String: String]] = []) async throws -> VoiceCommand {
        let places = savedPlaces.isEmpty ? "нет" : savedPlaces.map { "«\($0)»" }.joined(separator: ", ")
        let position = near.map { String(format: "Водитель сейчас около координат %.4f, %.4f.", $0.latitude, $0.longitude) } ?? ""
        let heard = polish.isEmpty
            ? text
            : "Русский распознаватель: «\(text)»\nПольский распознаватель: «\(polish)»"
        let system = """
        Ты — Claude, голосовой помощник водителя в автомобильном приложении Pulse Drive (Польша, язык обычно русский, \
        названия мест бывают польскими). Ты выполняешь команды приложению и отвечаешь на любые вопросы водителя. Текст получен распознаванием речи и может содержать ошибки — восстанавливай смысл.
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
        - add_stop — заехать куда-то по пути, не меняя конечный пункт: «заедем на заправку», «найди по пути кафе», \
        «нужен банкомат». Используй, когда навигация идёт и речь о попутной остановке или о поиске места на карте. \
        destination — короткий запрос для поиска (например «Orlen», «McDonald's», «bankomat»). \
        Водителю покажут несколько вариантов на выбор.
        - stop_navigation — закончить или отменить маршрут.
        - youtube — включить видео или музыку на YouTube; query — что искать (пусто, если просто открыть).
        - close_video — закрыть видео.
        - save_parking — запомнить, где оставлена машина.
        - to_parking — маршрут к оставленной машине.
        - guide — рассказать об интересных местах рядом (достопримечательности, история, природа, инженерные объекты).
        - quiet — замолчать: прервать рассказ или ответ.
        - chat — любой другой вопрос или разговор, не команда приложению: ответь сам в поле reply.
        - unknown — фразу невозможно разобрать.
        reply — для команд очень короткое подтверждение по-русски («Едем домой», «Ищу Orlen»). Для chat — сам ответ: \
        по-русски, по делу, обычно два-четыре предложения и не больше ста слов. Его прочитает вслух синтезатор речи, \
        поэтому без списков, разметки, скобок и сокращений; числа пиши так, чтобы их было удобно слушать. \
        Если не знаешь или данные могли устареть (новости, погода, пробки) — честно скажи об этом.
        Сейчас \(Date().formatted(date: .long, time: .shortened)).
        """
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["navigate", "add_stop", "stop_navigation", "youtube", "close_video",
                                                      "save_parking", "to_parking", "guide", "quiet", "chat",
                                                      "unknown"]],
                "destination": ["type": "string"],
                "query": ["type": "string"],
                "reply": ["type": "string"],
            ],
            "required": ["action", "reply"],
        ]
        let body: [String: Any] = [
            "model": ClaudeAPI.model,
            "max_tokens": 700,
            "system": system,
            "tools": [["name": "command", "description": "Команда водителя", "input_schema": schema]],
            "tool_choice": ["type": "tool", "name": "command"],
            "messages": history + [["role": "user", "content": heard]],
        ]
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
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
        if has(["интересн", "экскурс", "достопримечат", "что рядом", "расскажи о мест"]) {
            return VoiceCommand(action: .guide, reply: "Ищу интересное рядом")
        }
        if has(["замолчи", "хватит", "тихо", "помолчи"]) {
            return VoiceCommand(action: .quiet, reply: "Молчу")
        }
        if has(["заехать", "заедем", "по пути", "по дороге"]) {
            var query = t
            for word in ["нужно", "надо", "давай", "заехать", "заедем", "по пути", "по дороге", "найди", " на ", " в "] {
                query = query.replacingOccurrences(of: word, with: " ")
            }
            return VoiceCommand(action: .addStop, destination: query.trimmingCharacters(in: .whitespaces),
                                reply: "Ищу по пути")
        }
        if has(["стоп", "закончи навигацию", "отмени маршрут", "отмена маршрута", "заверши маршрут"]) {
            return VoiceCommand(action: .stopNavigation, reply: "Навигация закончена")
        }
        // «Построй маршрут на …» — в поиск идёт только название места.
        if let destination = RouteTrigger.destination(in: text) {
            return VoiceCommand(action: .navigate, destination: destination, reply: "Ищу «\(destination)»")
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

    @Published private(set) var phase: Phase = .idle {
        didSet {
            // Lab: команда договорена и выполнена — возвращаем то, что звучало до неё (гид, видео).
            if phase == .idle, oldValue != .idle { AudioCoordinator.shared.ended(.voice) }
        }
    }
    @Published private(set) var message: String?
    @Published private(set) var isError = false

    let voice = VoiceSearch()
    private var relay: AnyCancellable?
    private var clearTask: Task<Void, Never>?
    /// Последние реплики разговора с Claude — чтобы работали уточняющие вопросы.
    private var history: [[String: String]] = []
    private var historyDate = Date.distantPast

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
        // Обычная кнопка микрофона: без ожидания команды — разбирается любая фраза.
        if routeListeningUntil != nil, voice.isListening { voice.stop() }
        routeListeningUntil = nil
        voice.trigger = nil
        voice.onIgnored = nil
        guard !voice.isListening else { return }
        // Микрофон важнее: в Lab рассказ и видео ставятся на паузу и потом продолжаются,
        // в рабочей версии — прерываются, как раньше.
        if AudioCoordinator.shared.isActive {
            AudioCoordinator.shared.began(.voice)
        } else {
            Speaker.shared.stop()
            TourGuide.shared.stop()
        }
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
        routeListeningUntil = nil
        voice.trigger = nil
        voice.onIgnored = nil
        voice.stop()
        if phase == .listening { phase = .idle }
    }

    // MARK: Экран «Куда едем»: «Построй маршрут на …»

    /// До какого времени экран «Куда едем» слушает команду; nil — не слушает.
    @Published private(set) var routeListeningUntil: Date?

    /// Слушать команду «Построй маршрут на …» (владелец, 19.12.2026): фразы без неё отбрасываются на телефоне,
    /// в облако уходит только фраза с командой. Слушает до `seconds` секунд, фраза за фразой.
    func startRouteListening(seconds: TimeInterval = 90) {
        guard UserDefaults.standard.object(forKey: Self.autoRouteKey) as? Bool ?? true else { return }
        guard AppRouter.shared.navTarget == nil else { return }
        routeListeningUntil = Date().addingTimeInterval(seconds)
        listenForRoute()
    }

    func stopRouteListening() {
        guard routeListeningUntil != nil else { return }
        stop()
    }

    static let autoRouteKey = "voice.autoRoute"

    private func listenForRoute() {
        guard let until = routeListeningUntil, Date() < until, AppRouter.shared.navTarget == nil else {
            routeListeningUntil = nil
            voice.trigger = nil
            voice.onIgnored = nil
            if phase == .listening { phase = .idle }
            return
        }
        guard !voice.isListening, !voice.isRecognizing else { return }
        voice.trigger = { RouteTrigger.isCommand($0) }
        voice.onIgnored = { [weak self] in
            // Не команда или тишина — слушаем дальше, пока не истекло время.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.listenForRoute() }
        }
        phase = .listening
        voice.start(hints: placeNames()) { [weak self] text in
            Task { @MainActor in
                guard let self else { return }
                self.routeListeningUntil = nil
                self.voice.trigger = nil
                self.voice.onIgnored = nil
                await self.handle(text, polish: self.voice.polishTranscript)
            }
        }
        // Нет доступа к микрофону — не крутимся впустую.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.routeListeningUntil != nil, !self.voice.isListening, !self.voice.isRecognizing,
                  self.voice.problem != nil else { return }
            self.routeListeningUntil = nil
            self.phase = .idle
            self.show(self.voice.problem, error: true)
        }
    }

    /// Один ответ «да / нет» (вопрос «Сохранить ли новое место назначения?»); тишина — ответа нет.
    func askYesNo(_ done: @escaping (Bool?) -> Void) {
        guard !voice.isListening, !voice.isRecognizing else { return done(nil) }
        voice.trigger = nil
        voice.onIgnored = nil
        phase = .listening
        voice.start { [weak self] text in
            Task { @MainActor in
                self?.phase = .idle
                done(YesNo.parse(text))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self, !self.voice.isListening, self.phase == .listening else { return }
            self.phase = .idle
        }
    }

    func toggle() { voice.isListening ? stop() : listen() }

    // MARK: Выполнение

    private func handle(_ text: String, polish: String) async {
        // Lab: повседневные команды приборов — сразу на телефоне, без сети и Claude (C2).
        if AppVariant.newInterface, let intent = DashboardIntent.parse(text) {
            DashboardControl.apply(intent)
            phase = .idle
            return show(intent.reply)
        }
        phase = .thinking(text)
        let router = AppRouter.shared
        // Разговор старше десяти минут — начинаем заново.
        if Date().timeIntervalSince(historyDate) > 600 { history = [] }
        let (command, viaClaude) = await CommandParser.parse(
            text, polish: polish, savedPlaces: placeNames(), navigating: router.navTarget != nil,
            near: CarTripService.shared.liveCoordinate, history: history)
        phase = .idle
        if viaClaude {
            history.append(["role": "user", "content": text])
            let said = command.reply ?? ""
            history.append(["role": "assistant", "content": said.isEmpty ? command.action.rawValue : said])
            history = Array(history.suffix(8))
            historyDate = Date()
        }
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

        case .addStop:
            let query = command.destination?.trimmingCharacters(in: .whitespaces) ?? ""
            guard !query.isEmpty else { return show("Не поняла, что найти: «\(text)»", error: true) }
            if router.navTarget != nil {
                router.searchRequest = SearchRequest(query: query)
                show("Ищу по пути: \(query)" + suffix)
            } else if let found = await PlaceResolver.resolve(query, near: CarTripService.shared.liveCoordinate,
                                                              keywords: false) {
                router.navigate(name: found.name, lat: found.lat, lon: found.lon)
                show("Едем: \(found.name)" + suffix)
            } else {
                show("Не нашла «\(query)»", error: true)
            }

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

        case .guide:
            show((command.reply ?? "Ищу интересное рядом") + suffix)
            TourGuide.shared.tell()

        case .quiet:
            Speaker.shared.stop()
            TourGuide.shared.stop()

        case .chat:
            guard let reply = command.reply, !reply.isEmpty else {
                return show("Не поняла: «\(text)»", error: true)
            }
            show(reply, seconds: 25)
            Speaker.shared.say(reply)

        case .unknown:
            show("Не поняла: «\(text)»", error: true)
        }
    }

    private func placeNames() -> [String] {
        let context = MainStore.shared.container.mainContext
        return ((try? context.fetch(FetchDescriptor<SavedPlace>())) ?? []).map(\.name)
    }

    private func show(_ text: String?, error: Bool = false, seconds: Double = 6) {
        message = text
        isError = error
        clearTask?.cancel()
        guard text != nil else { return }
        clearTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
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
