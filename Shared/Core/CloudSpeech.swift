import Foundation

// Облачная озвучка и распознавание речи (Lab): Google Cloud по умолчанию, OpenAI — на выбор.
// Здесь только то, что не зависит от iOS: запросы, разбор ответов, нарезка текста, WAV. Сеть — в приложении.

/// Чем озвучивать гида и ответы.
enum VoiceProvider: String, CaseIterable, Identifiable, Codable {
    case system
    case google
    case openai

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "Голос iPhone"
        case .google: return "Google Cloud"
        case .openai: return "OpenAI"
        }
    }
}

/// Чем распознавать голосовые команды.
enum RecognitionProvider: String, CaseIterable, Identifiable, Codable {
    case apple
    case google
    case openai

    var id: String { rawValue }

    var title: String {
        switch self {
        case .apple: return "Apple (как раньше)"
        case .google: return "Google Cloud"
        case .openai: return "OpenAI"
        }
    }
}

/// Голос облачного сервиса: имя для запроса и подпись в настройках.
struct SpeechVoice: Identifiable, Equatable {
    let name: String
    let title: String

    var id: String { name }
}

/// Нарезка длинного текста на куски для облачной озвучки: по предложениям, не длиннее предела.
enum SpeechChunks {
    static func split(_ text: String, maxChars: Int) -> [String] {
        let cleaned = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        var sentences: [String] = []
        var current = ""
        for char in cleaned {
            current.append(char)
            if ".!?…".contains(char) {
                sentences.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            sentences.append(current.trimmingCharacters(in: .whitespaces))
        }
        var chunks: [String] = []
        var chunk = ""
        for sentence in sentences {
            // Очень длинное предложение режем по словам.
            for piece in hardSplit(sentence, maxChars: maxChars) {
                if chunk.isEmpty {
                    chunk = piece
                } else if chunk.count + 1 + piece.count <= maxChars {
                    chunk += " " + piece
                } else {
                    chunks.append(chunk)
                    chunk = piece
                }
            }
        }
        if !chunk.isEmpty { chunks.append(chunk) }
        return chunks
    }

    private static func hardSplit(_ sentence: String, maxChars: Int) -> [String] {
        guard sentence.count > maxChars else { return [sentence] }
        var parts: [String] = []
        var part = ""
        for word in sentence.split(separator: " ") {
            if part.isEmpty {
                part = String(word)
            } else if part.count + 1 + word.count <= maxChars {
                part += " " + word
            } else {
                parts.append(part)
                part = String(word)
            }
        }
        if !part.isEmpty { parts.append(part) }
        return parts
    }
}

/// WAV-файл из 16-битного моно PCM.
enum WAVFile {
    static func wrap(pcm16 pcm: Data, sampleRate: Int) -> Data {
        var data = Data()
        func u32(_ value: Int) { var v = UInt32(value).littleEndian; data.append(Data(bytes: &v, count: 4)) }
        func u16(_ value: Int) { var v = UInt16(value).littleEndian; data.append(Data(bytes: &v, count: 2)) }
        data.append(Data("RIFF".utf8)); u32(36 + pcm.count); data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1); u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(pcm.count)
        data.append(pcm)
        return data
    }
}

/// Google Cloud Text-to-Speech и Speech-to-Text (REST, ключ API).
enum GoogleSpeech {
    /// Русские голоса Chirp 3 HD (имя голоса и подпись).
    static let voices: [SpeechVoice] = [
        SpeechVoice(name: "ru-RU-Chirp3-HD-Aoede", title: "Аоэда — женский"),
        SpeechVoice(name: "ru-RU-Chirp3-HD-Kore", title: "Кора — женский"),
        SpeechVoice(name: "ru-RU-Chirp3-HD-Leda", title: "Леда — женский"),
        SpeechVoice(name: "ru-RU-Chirp3-HD-Charon", title: "Харон — мужской"),
        SpeechVoice(name: "ru-RU-Chirp3-HD-Puck", title: "Пак — мужской"),
        SpeechVoice(name: "ru-RU-Chirp3-HD-Orus", title: "Орус — мужской"),
    ]
    static let defaultVoice = "ru-RU-Chirp3-HD-Aoede"
    /// Предел запроса — 5000 байт; русская буква — два байта, оставляем запас.
    static let maxChars = 1500

    static let ttsURL = "https://texttospeech.googleapis.com/v1/text:synthesize"
    static let sttURL = "https://speech.googleapis.com/v1p1beta1/speech:recognize"

    static func ttsBody(text: String, voice: String) throws -> Data {
        let body: [String: Any] = [
            "input": ["text": text],
            "voice": ["languageCode": "ru-RU", "name": voice],
            "audioConfig": ["audioEncoding": "MP3"],
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Звук MP3 из ответа; nil — ответа нет.
    static func parseTTS(_ data: Data) -> Data? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let base64 = json["audioContent"] as? String else { return nil }
        return Data(base64Encoded: base64)
    }

    /// Распознавание: русский, запасной язык — польский; подсказки — названия своих мест и улиц.
    /// `polish: false` — без польского запасного языка (если модель его не принимает, приложение повторяет так).
    static func sttBody(pcm16: Data, sampleRate: Int, hints: [String], polish: Bool = true) throws -> Data {
        var config: [String: Any] = [
            "encoding": "LINEAR16",
            "sampleRateHertz": sampleRate,
            "languageCode": "ru-RU",
            "model": "latest_short",
            "enableAutomaticPunctuation": true,
        ]
        if polish { config["alternativeLanguageCodes"] = ["pl-PL"] }
        let phrases = Array(hints.filter { !$0.isEmpty }.prefix(400))
        if !phrases.isEmpty { config["speechContexts"] = [["phrases": phrases, "boost": 12]] }
        let body: [String: Any] = ["config": config, "audio": ["content": pcm16.base64EncodedString()]]
        return try JSONSerialization.data(withJSONObject: body)
    }

    static func parseSTT(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return nil }
        let text = results.compactMap { ($0["alternatives"] as? [[String: Any]])?.first?["transcript"] as? String }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : text
    }

    /// Сообщение об ошибке из ответа Google («API not enabled», «key not valid»…).
    static func errorMessage(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }
}

/// OpenAI: озвучка gpt-4o-mini-tts и распознавание gpt-4o-mini-transcribe.
enum OpenAISpeech {
    static let voices: [SpeechVoice] = [
        SpeechVoice(name: "coral", title: "Coral — женский"), SpeechVoice(name: "nova", title: "Nova — женский"), SpeechVoice(name: "shimmer", title: "Shimmer — женский"),
        SpeechVoice(name: "sage", title: "Sage — женский"), SpeechVoice(name: "ash", title: "Ash — мужской"), SpeechVoice(name: "onyx", title: "Onyx — мужской"), SpeechVoice(name: "echo", title: "Echo — мужской"),
    ]
    static let defaultVoice = "coral"
    static let maxChars = 1500

    static let ttsURL = "https://api.openai.com/v1/audio/speech"
    static let sttURL = "https://api.openai.com/v1/audio/transcriptions"
    static let ttsModel = "gpt-4o-mini-tts"
    static let sttModel = "gpt-4o-mini-transcribe"

    static func ttsBody(text: String, voice: String) throws -> Data {
        let body: [String: Any] = [
            "model": ttsModel,
            "voice": voice,
            "input": text,
            "instructions": "Говори по-русски, как живой экскурсовод: спокойно, естественно, с правильными ударениями. Польские названия произноси по-польски.",
            "response_format": "mp3",
        ]
        return try JSONSerialization.data(withJSONObject: body)
    }

    /// Тело запроса распознавания (multipart/form-data).
    static func transcriptionBody(wav: Data, hints: [String], boundary: String) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", sttModel)
        let names = hints.prefix(60).joined(separator: ", ")
        field("prompt", "Команда водителю навигатора, по-русски; названия мест и улиц часто польские." +
              (names.isEmpty ? "" : " Возможные названия: \(names)."))
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"command.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    static func parseTranscription(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        return text
    }

    static func errorMessage(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = json["error"] as? [String: Any] else { return nil }
        return error["message"] as? String
    }
}
