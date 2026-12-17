import Foundation
import AVFoundation
import Security

/// Ключи облачных голосовых сервисов. Источник — секрет сборки (Info.plist) или поле в настройках (Keychain телефона).
/// В журналы, отчёты и GitHub ключи не попадают.
enum CloudKeys {
    enum Service: String {
        case google = "pulse.cloud.google"
        case openai = "pulse.cloud.openai"

        var infoKey: String { self == .google ? "GoogleCloudApiKey" : "OpenAIApiKey" }
    }

    static func key(_ service: Service) -> String? {
        let fromBuild = (Bundle.main.object(forInfoDictionaryKey: service.infoKey) as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        if !fromBuild.isEmpty, !fromBuild.hasPrefix("$(") { return fromBuild }
        return readKeychain(service.rawValue)
    }

    static func fromBuild(_ service: Service) -> Bool {
        let value = Bundle.main.object(forInfoDictionaryKey: service.infoKey) as? String ?? ""
        return !value.trimmingCharacters(in: .whitespaces).isEmpty && !value.hasPrefix("$(")
    }

    static func save(_ value: String, for service: Service) {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: service.rawValue]
        SecItemDelete(query as CFDictionary)
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(trimmed.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func readKeychain(_ account: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrAccount as String: account,
                                    kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
        return text
    }
}

/// Выбор голоса и распознавания (вкладка «Авто» → «Голос»).
enum VoiceSettings {
    static let voiceProviderKey = "voice.provider"
    static let recognitionKey = "voice.recognition"
    static let googleVoiceKey = "voice.google.name"
    static let openAIVoiceKey = "voice.openai.name"

    /// Lab по умолчанию — Google (решение владельца); рабочая сборка — голос iPhone и Apple, как раньше.
    static var voiceProvider: VoiceProvider {
        let stored = UserDefaults.standard.string(forKey: voiceProviderKey) ?? ""
        return VoiceProvider(rawValue: stored) ?? (AppVariant.newInterface ? .google : .system)
    }

    static var recognition: RecognitionProvider {
        let stored = UserDefaults.standard.string(forKey: recognitionKey) ?? ""
        return RecognitionProvider(rawValue: stored) ?? (AppVariant.newInterface ? .google : .apple)
    }

    static var googleVoice: String { UserDefaults.standard.string(forKey: googleVoiceKey) ?? GoogleSpeech.defaultVoice }
    static var openAIVoice: String { UserDefaults.standard.string(forKey: openAIVoiceKey) ?? OpenAISpeech.defaultVoice }

    /// Облачная озвучка доступна: выбран облачный голос и есть ключ.
    static var cloudVoiceReady: Bool {
        switch voiceProvider {
        case .system: return false
        case .google: return CloudKeys.key(.google) != nil
        case .openai: return CloudKeys.key(.openai) != nil
        }
    }

    /// Облачное распознавание: выбрано, есть ключ и не выключено в «Конфиденциальности».
    static var cloudRecognitionReady: Bool {
        guard PrivacySettings.isEnabled(.cloudVoice) else { return false }
        switch recognition {
        case .apple: return false
        case .google: return CloudKeys.key(.google) != nil
        case .openai: return CloudKeys.key(.openai) != nil
        }
    }
}

enum CloudVoiceError: LocalizedError, Equatable {
    case noKey
    case server(String)
    case empty

    var errorDescription: String? {
        switch self {
        case .noKey: return "нет ключа"
        case .server(let message): return message
        case .empty: return "пустой ответ"
        }
    }
}

/// Сетевые запросы к облачным голосовым сервисам.
enum CloudVoice {
    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "" }

    /// Озвучить кусок текста: MP3.
    static func synthesize(_ text: String, provider: VoiceProvider) async throws -> Data {
        switch provider {
        case .system:
            throw CloudVoiceError.noKey
        case .google:
            guard let key = CloudKeys.key(.google) else { throw CloudVoiceError.noKey }
            var request = URLRequest(url: URL(string: "\(GoogleSpeech.ttsURL)?key=\(key)")!)
            request.httpMethod = "POST"
            request.timeoutInterval = 15
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            // Ключ ограничен приложением iOS — Google проверяет идентификатор приложения в заголовке.
            request.setValue(bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
            request.httpBody = try GoogleSpeech.ttsBody(text: text, voice: VoiceSettings.googleVoice)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, let audio = GoogleSpeech.parseTTS(data) else {
                throw CloudVoiceError.server(GoogleSpeech.errorMessage(data) ?? "Google не ответил")
            }
            return audio
        case .openai:
            guard let key = CloudKeys.key(.openai) else { throw CloudVoiceError.noKey }
            var request = URLRequest(url: URL(string: OpenAISpeech.ttsURL)!)
            request.httpMethod = "POST"
            request.timeoutInterval = 20
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.httpBody = try OpenAISpeech.ttsBody(text: text, voice: VoiceSettings.openAIVoice)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else {
                throw CloudVoiceError.server(OpenAISpeech.errorMessage(data) ?? "OpenAI не ответил")
            }
            return data
        }
    }

    /// Распознать записанную фразу (16 кГц, моно, 16 бит).
    static func transcribe(pcm16: Data, sampleRate: Int, hints: [String], provider: RecognitionProvider) async throws -> String {
        switch provider {
        case .apple:
            throw CloudVoiceError.noKey
        case .google:
            guard let key = CloudKeys.key(.google) else { throw CloudVoiceError.noKey }
            func send(polish: Bool) async throws -> (Data, Int) {
                var request = URLRequest(url: URL(string: "\(GoogleSpeech.sttURL)?key=\(key)")!)
                request.httpMethod = "POST"
                request.timeoutInterval = 6
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue(bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
                request.httpBody = try GoogleSpeech.sttBody(pcm16: pcm16, sampleRate: sampleRate, hints: hints, polish: polish)
                let (data, response) = try await URLSession.shared.data(for: request)
                return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
            }
            var (data, status) = try await send(polish: true)
            // Если модель не принимает запасной польский язык — повторяем только с русским.
            if status == 400 { (data, status) = try await send(polish: false) }
            guard status == 200 else { throw CloudVoiceError.server(GoogleSpeech.errorMessage(data) ?? "Google не ответил") }
            guard let text = GoogleSpeech.parseSTT(data) else { throw CloudVoiceError.empty }
            return text
        case .openai:
            guard let key = CloudKeys.key(.openai) else { throw CloudVoiceError.noKey }
            let boundary = "pulse-\(UUID().uuidString)"
            var request = URLRequest(url: URL(string: OpenAISpeech.sttURL)!)
            request.httpMethod = "POST"
            request.timeoutInterval = 8
            request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.httpBody = OpenAISpeech.transcriptionBody(wav: WAVFile.wrap(pcm16: pcm16, sampleRate: sampleRate),
                                                              hints: hints, boundary: boundary)
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                throw CloudVoiceError.server(OpenAISpeech.errorMessage(data) ?? "OpenAI не ответил")
            }
            guard let text = OpenAISpeech.parseTranscription(data) else { throw CloudVoiceError.empty }
            return text
        }
    }
}

/// Запись фразы для облачного распознавания: переводит звук микрофона в 16 кГц моно 16 бит. Не больше 20 секунд.
final class CommandAudioRecorder {
    static let sampleRate = 16_000
    private let converter: AVAudioConverter?
    private let target: AVAudioFormat
    private let lock = NSLock()
    private var pcm = Data()

    init(input: AVAudioFormat) {
        target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(Self.sampleRate), channels: 1, interleaved: true)!
        converter = AVAudioConverter(from: input, to: target)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard let converter else { return }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
        var fed = false
        var error: NSError?
        _ = converter.convert(to: output, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, let channel = output.int16ChannelData else { return }
        let bytes = Data(bytes: channel[0], count: Int(output.frameLength) * 2)
        lock.lock()
        if pcm.count < Self.sampleRate * 2 * 20 { pcm.append(bytes) }
        lock.unlock()
    }

    var audio: Data {
        lock.lock()
        defer { lock.unlock() }
        return pcm
    }
}
