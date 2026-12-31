import Foundation
import Speech
import AVFoundation
import MapKit
import SwiftData

/// Общий маршрутизатор приложения: навигатор открывается поверх любого экрана — из «Мест» и из Siri.
final class AppRouter: ObservableObject {
    static let shared = AppRouter()
    /// Выбранная вкладка: приложение открывается на «Куда едем» (владелец, 19.12.2026).
    @Published var selectedTab: MainTab = .go
    /// Приехали в место, которого нет среди сохранённых, — спросить, сохранить ли его.
    @Published var arrivalToSave: NavTarget?
    /// Итог импорта поездок (файл открыт из «Поделиться» или выбран в «Истории»).
    @Published var importSummary: TripImporter.Summary?
    @Published var navTarget: NavTarget? {
        didSet { if navTarget == nil { lastDestination = nil } }
    }
    /// Куда ведёт навигатор сейчас (с учётом перестроений) — чтобы повторное «Поехали» не строило маршрут заново.
    private var lastDestination: (lat: Double, lon: Double)?
    /// Новая цель, пока навигатор уже открыт: он перестраивает маршрут, не закрываясь.
    @Published var rerouteTarget: NavTarget?
    /// Голосовая просьба открыть или закрыть видео в навигаторе.
    @Published var videoRequest: VideoRequest?
    /// Голосовая просьба найти место по пути — навигатор показывает варианты на выбор.
    @Published var searchRequest: SearchRequest?
    /// Навигатор свёрнут: маршрут идёт, а на экране вкладки приложения.
    @Published var navMinimized = false
    /// «15:34 · 9 мин · 3,5 км» — для плашки свёрнутого навигатора.
    @Published var navStatus = ""

    /// Открыть навигатор к точке (или внешний навигатор, если ключа Google нет).
    func navigate(name: String, lat: Double, lon: Double) {
        if GoogleNav.isAvailable {
            let target = NavTarget(name: name, lat: lat, lon: lon)
            // Lab (D, квоты): повторное «Поехали» туда же, пока навигатор уже ведёт, — не новый маршрут.
            if AppVariant.newInterface, navTarget != nil,
               let current = lastDestination ?? navTarget.map({ ($0.lat, $0.lon) }),
               RouteQuotaLog.isSameDestination(current, (lat, lon)) {
                navMinimized = false
                return
            }
            lastDestination = (lat, lon)
            if navTarget != nil {
                rerouteTarget = target
            } else {
                navStatus = ""
                navTarget = target
            }
            navMinimized = false
        } else {
            RouteLauncher.open(lat: lat, lon: lon, name: name)
        }
    }
}

/// Вкладки нового интерфейса Lab (этапы C, D).
enum MainTab: Hashable {
    case go, trip, history, map, auto, lab
}

/// Распознавание голоса: одна фраза — пункт назначения.
/// Фразу одновременно слушают два распознавателя — русский и польский: команда обычно звучит по-русски,
/// а названия улиц — по-польски, и русский распознаватель их коверкает («Prądnicka» → «Бронницкая»).
final class VoiceSearch: NSObject, ObservableObject {
    /// Идёт запись с микрофона (в любом экземпляре) — другим нельзя менять звуковую сессию.
    static var recording = false

    @Published private(set) var isListening = false
    @Published private(set) var transcript = ""
    /// Та же фраза глазами польского распознавателя; пусто, если он недоступен.
    private(set) var polishTranscript = ""
    @Published private(set) var problem: String?
    /// Фраза записана и отправлена в облачное распознавание (Lab), ждём ответ.
    @Published private(set) var isRecognizing = false
    /// Чем распознана последняя фраза: «Google Cloud», «OpenAI» или «Apple».
    private(set) var lastEngine = "Apple"
    /// Последняя ошибка облачного распознавания (для экрана «Голос»).
    private(set) var cloudProblem: String?
    /// Запись фразы для облачного распознавания; nil — облако не используется.
    private var recorder: CommandAudioRecorder?
    /// Ожидание команды («Построй маршрут на …»): фраза без неё отбрасывается без облака и без ответа,
    /// вместо этого вызывается `onIgnored` (и при тишине тоже).
    var trigger: ((String) -> Bool)?
    var onIgnored: (() -> Void)?

    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var polishRequest: SFSpeechAudioBufferRecognitionRequest?
    private var polishTask: SFSpeechRecognitionTask?
    private let polishRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "pl-PL"))
    private var silenceTimer: Timer?
    private var onFinish: ((String) -> Void)?

    /// Язык распознавания: русский, если поддерживается, иначе язык телефона.
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")) ?? SFSpeechRecognizer()

    /// Слова-подсказки для распознавания (названия своих мест).
    private var hints: [String] = []

    /// Слушать фразу; `done` получает распознанный текст после паузы в речи.
    func start(hints: [String] = [], done: @escaping (String) -> Void) {
        guard !isListening, !isRecognizing else { return }
        self.hints = hints
        onFinish = done
        problem = nil
        transcript = ""
        polishTranscript = ""
        SFSpeechRecognizer.requestAuthorization { status in
            DispatchQueue.main.async {
                guard status == .authorized else {
                    self.problem = "Нет доступа к распознаванию речи: Настройки → Pulse Drive"
                    return
                }
                AVAudioApplication.requestRecordPermission { granted in
                    DispatchQueue.main.async {
                        guard granted else {
                            self.problem = "Нет доступа к микрофону: Настройки → Pulse Drive"
                            return
                        }
                        self.begin()
                    }
                }
            }
        }
    }

    private func begin() {
        guard let recognizer, recognizer.isAvailable else {
            problem = "Распознавание речи сейчас недоступно"
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetooth])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            problem = "Микрофон занят"
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Облачный разбор выключен — речь распознаётся на iPhone (если он умеет для этого языка).
        if !PrivacySettings.isEnabled(.cloudVoice) { request.requiresOnDeviceRecognition = true }
        // Распознавание на устройстве обрывало фразу на первой короткой паузе («isFinal» через секунду),
        // поэтому iOS сама выбирает: серверы Apple при связи, модель телефона без неё.
        request.taskHint = .search
        request.contextualStrings = hints
        self.request = request
        // Второй распознаватель — польский, на том же звуке.
        var polish: SFSpeechAudioBufferRecognitionRequest?
        if let polishRecognizer, polishRecognizer.isAvailable {
            let second = SFSpeechAudioBufferRecognitionRequest()
            second.shouldReportPartialResults = true
            if !PrivacySettings.isEnabled(.cloudVoice) { second.requiresOnDeviceRecognition = true }
            second.taskHint = .search
            second.contextualStrings = hints
            polish = second
        }
        polishRequest = polish
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        // Lab: та же фраза пишется для облачного распознавания (Google или OpenAI); Apple остаётся для
        // живого текста на экране и для определения конца фразы.
        let recorder = VoiceSettings.cloudRecognitionReady ? CommandAudioRecorder(input: format) : nil
        self.recorder = recorder
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
            polish?.append(buffer)
            recorder?.append(buffer)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            problem = "Не удалось включить микрофон"
            return
        }
        isListening = true
        Self.recording = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.isListening else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    if !text.isEmpty { self.transcript = text }
                    self.restartSilenceTimer()
                    // «Конец фразы» от распознавателя слушаем, только когда человек уже что-то сказал
                    // и прошло хотя бы три секунды: иначе обрывается на вдохе.
                    if result.isFinal, !self.transcript.isEmpty, self.elapsed > 3 { self.finish() }
                } else if error != nil {
                    // Ошибка без текста в первые секунды — обычно «речь ещё не началась»: ждём таймер.
                    if !self.transcript.isEmpty || self.elapsed > 6 { self.finish() }
                }
            }
        }
        if let polish, let polishRecognizer {
            polishTask = polishRecognizer.recognitionTask(with: polish) { [weak self] result, _ in
                guard let text = result?.bestTranscription.formattedString else { return }
                DispatchQueue.main.async {
                    guard let self, self.isListening else { return }
                    self.polishTranscript = text
                    // Польская речь тоже продлевает ожидание, даже если русский распознаватель молчит.
                    if !text.isEmpty { self.restartSilenceTimer() }
                }
            }
        }
        startedAt = Date()
        restartSilenceTimer(after: 7)
    }

    private var startedAt = Date()
    private var elapsed: TimeInterval { Date().timeIntervalSince(startedAt) }

    /// Пауза в речи 2,2 с — фраза закончена.
    private func restartSilenceTimer(after seconds: TimeInterval = 2.2) {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            self?.finish()
        }
    }

    func stop() { finish() }

    private func finish() {
        guard isListening else { return }
        isListening = false
        Self.recording = false
        silenceTimer?.invalidate()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        polishRequest?.endAudio()
        polishTask?.cancel()
        polishRequest = nil
        polishTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        let text = transcript.trimmingCharacters(in: .whitespaces)
        let callback = onFinish
        onFinish = nil
        let audio = recorder?.audio ?? Data()
        recorder = nil
        lastEngine = "Apple"
        if let trigger, !(trigger(text) || trigger(polishTranscript)) {
            onIgnored?()
            return
        }
        // Меньше полусекунды звука или ни один распознаватель ничего не услышал — нечего отправлять.
        let heard = !text.isEmpty || !polishTranscript.isEmpty
        if let callback, heard, audio.count > CommandAudioRecorder.sampleRate {
            let provider = VoiceSettings.recognition
            let hints = self.hints
            isRecognizing = true
            Task { @MainActor in
                let cloud = await Self.cloudTranscript(audio, hints: hints, provider: provider)
                self.isRecognizing = false
                switch cloud {
                case .success(let better):
                    self.cloudProblem = nil
                    self.lastEngine = provider.title
                    self.transcript = better
                    // Облако уже слушало и по-польски — польская расшифровка Apple только сбила бы.
                    self.polishTranscript = ""
                    callback(better)
                case .failure(let error):
                    // «Пустой ответ» — просто тишина, это не ошибка сервиса.
                    if (error as? CloudVoiceError) != .empty {
                        self.cloudProblem = "\(provider.title): \(error.localizedDescription)"
                    }
                    if !text.isEmpty { callback(text) }
                }
            }
            return
        }
        if !text.isEmpty { callback?(text) }
    }

    /// Облачное распознавание не дольше 4 секунд; дольше — остаётся расшифровка Apple.
    private static func cloudTranscript(_ audio: Data, hints: [String],
                                        provider: RecognitionProvider) async -> Result<String, Error> {
        await withTaskGroup(of: Result<String, Error>.self) { group in
            group.addTask {
                do {
                    return .success(try await CloudVoice.transcribe(pcm16: audio, sampleRate: CommandAudioRecorder.sampleRate,
                                                                    hints: hints, provider: provider))
                } catch {
                    return .failure(error)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                return .failure(CloudVoiceError.server("нет ответа за 4 секунды"))
            }
            let first = await group.next() ?? .failure(CloudVoiceError.empty)
            group.cancelAll()
            return first
        }
    }
}

/// Поиск места по фразе: сначала свои места («домой», «на работу», по названию), затем карты рядом.
enum PlaceResolver {
    struct Found {
        var name: String
        var lat: Double
        var lon: Double
    }

    /// `category` — "home" или "work", если команда уже разобрана (Claude); `keywords: false` — не искать
    /// «домой»/«работу» по словам фразы (Claude уже решил, что это другое место).
    @MainActor
    static func resolve(_ phrase: String, near: CLLocationCoordinate2D?,
                        category forced: String? = nil, keywords: Bool = true) async -> Found? {
        let text = phrase.lowercased()
            .replacingOccurrences(of: "поехали ", with: "")
            .replacingOccurrences(of: "едем ", with: "")
            .trimmingCharacters(in: .whitespaces)
        let context = MainStore.shared.container.mainContext
        let places = (try? context.fetch(FetchDescriptor<SavedPlace>())) ?? []
        var category: String? = forced
        if category == nil, keywords {
            if ["домой", "дом", "home"].contains(where: text.contains) {
                category = "home"
            } else if ["на работу", "работа", "работу"].contains(where: text.contains) {
                category = "work"
            }
        }
        if let category, let place = places.first(where: { $0.category == category }) {
            return Found(name: place.name, lat: place.lat, lon: place.lon)
        }
        if forced != nil { return nil }
        if let place = places.first(where: { text.contains($0.name.lowercased()) || $0.name.lowercased().contains(text) }) {
            return Found(name: place.name, lat: place.lat, lon: place.lon)
        }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = phrase
        if let near {
            request.region = MKCoordinateRegion(center: near, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
        }
        guard let item = try? await MKLocalSearch(request: request).start().mapItems.first else { return nil }
        let coordinate = item.placemark.coordinate
        return Found(name: item.name ?? phrase, lat: coordinate.latitude, lon: coordinate.longitude)
    }
}
