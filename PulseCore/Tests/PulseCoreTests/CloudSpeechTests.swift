import Foundation
import XCTest
@testable import PulseCore

/// Облачная озвучка и распознавание: запросы и разбор ответов без сети.
final class CloudSpeechTests: XCTestCase {
    func testChunksKeepSentencesAndLimit() {
        let text = "Слева замок Вавель. Его строили веками! Справа — Висла? " + String(repeating: "очень длинное слово ", count: 120)
        let chunks = SpeechChunks.split(text, maxChars: 300)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.count <= 300 })
        XCTAssertTrue(chunks[0].hasPrefix("Слева замок Вавель. Его строили веками! Справа — Висла?"))
        XCTAssertEqual(chunks.joined(separator: " ").split(separator: " ").count, text.split(separator: " ").count,
                       "ни одно слово не потеряно")
        XCTAssertEqual(SpeechChunks.split("  ", maxChars: 100), [])
    }

    func testWavHeader() {
        let wav = WAVFile.wrap(pcm16: Data(count: 320), sampleRate: 16_000)
        XCTAssertEqual(wav.count, 44 + 320)
        XCTAssertEqual(String(decoding: wav.prefix(4), as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: wav[8..<12], as: UTF8.self), "WAVE")
        XCTAssertEqual(wav[24], 0x80) // 16000 = 0x3E80, младший байт
        XCTAssertEqual(wav[25], 0x3E)
    }

    func testGoogleTTSRequestAndResponse() throws {
        let body = try GoogleSpeech.ttsBody(text: "Привет", voice: GoogleSpeech.defaultVoice)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual((json["voice"] as? [String: Any])?["name"] as? String, "ru-RU-Chirp3-HD-Aoede")
        XCTAssertEqual((json["input"] as? [String: Any])?["text"] as? String, "Привет")
        let audio = Data([1, 2, 3])
        let response = try JSONSerialization.data(withJSONObject: ["audioContent": audio.base64EncodedString()])
        XCTAssertEqual(GoogleSpeech.parseTTS(response), audio)
        let error = try JSONSerialization.data(withJSONObject: ["error": ["code": 403, "message": "API not enabled"]])
        XCTAssertNil(GoogleSpeech.parseTTS(error))
        XCTAssertEqual(GoogleSpeech.errorMessage(error), "API not enabled")
    }

    func testGoogleSTTRequestAndResponse() throws {
        let body = try GoogleSpeech.sttBody(pcm16: Data([0, 1, 2, 3]), sampleRate: 16_000, hints: ["Prądnicka", "Дом"])
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let config = try XCTUnwrap(json["config"] as? [String: Any])
        XCTAssertEqual(config["languageCode"] as? String, "ru-RU")
        XCTAssertEqual(config["alternativeLanguageCodes"] as? [String], ["pl-PL"])
        XCTAssertEqual(((config["speechContexts"] as? [[String: Any]])?.first?["phrases"]) as? [String], ["Prądnicka", "Дом"])
        let plain = try XCTUnwrap(JSONSerialization.jsonObject(with: GoogleSpeech.sttBody(pcm16: Data(), sampleRate: 16_000, hints: [], polish: false)) as? [String: Any])
        XCTAssertNil((plain["config"] as? [String: Any])?["alternativeLanguageCodes"])
        let response = try JSONSerialization.data(withJSONObject: ["results": [
            ["alternatives": [["transcript": "поехали на Prądnicka", "confidence": 0.9]]],
            ["alternatives": [["transcript": "двенадцать"]]],
        ]])
        XCTAssertEqual(GoogleSpeech.parseSTT(response), "поехали на Prądnicka двенадцать")
        XCTAssertNil(GoogleSpeech.parseSTT(try JSONSerialization.data(withJSONObject: [String: Any]())))
    }

    func testOpenAIRequestsAndResponse() throws {
        let tts = try XCTUnwrap(JSONSerialization.jsonObject(with: OpenAISpeech.ttsBody(text: "Привет", voice: "coral")) as? [String: Any])
        XCTAssertEqual(tts["model"] as? String, "gpt-4o-mini-tts")
        XCTAssertEqual(tts["voice"] as? String, "coral")
        let body = OpenAISpeech.transcriptionBody(wav: Data([9, 9]), hints: ["Prądnicka"], boundary: "XYZ")
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"model\"\r\n\r\ngpt-4o-mini-transcribe"))
        XCTAssertTrue(text.contains("Prądnicka"))
        XCTAssertTrue(text.hasSuffix("--XYZ--\r\n"))
        XCTAssertEqual(OpenAISpeech.parseTranscription(try JSONSerialization.data(withJSONObject: ["text": " домой "])), "домой")
        XCTAssertNil(OpenAISpeech.parseTranscription(try JSONSerialization.data(withJSONObject: ["text": ""])))
    }
}
