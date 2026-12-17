import Foundation
import AVFoundation

/// Общий голос приложения: рассказ гида, ответы Claude, предупреждения о камерах. Фразы звучат по очереди.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = Speaker()

    private let synthesizer = AVSpeechSynthesizer()
    private var completions: [AVSpeechUtterance: () -> Void] = [:]

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { synthesizer.isSpeaking }

    /// Произнести по-русски; `done` вызывается, когда фраза договорена или прервана.
    func say(_ text: String, done: (() -> Void)? = nil) {
        // Пока микрофон слушает команду, звуковую сессию не трогаем.
        if !VoiceSearch.recording {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
            try? session.setActive(true)
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ru-RU")
        if let done { completions[utterance] = done }
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// Приостановить рассказ на границе слова (уступить более важному звуку).
    func pause() {
        if synthesizer.isSpeaking { synthesizer.pauseSpeaking(at: .word) }
    }

    /// Продолжить приостановленный рассказ.
    func resume() {
        guard synthesizer.isPaused else { return }
        if !VoiceSearch.recording {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
            try? session.setActive(true)
        }
        synthesizer.continueSpeaking()
    }

    private func ended(_ utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            self.completions.removeValue(forKey: utterance)?()
            if !self.synthesizer.isSpeaking, !VoiceSearch.recording {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        ended(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        ended(utterance)
    }
}
