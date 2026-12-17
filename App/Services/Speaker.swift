import Foundation
import AVFoundation

/// Общий голос приложения: рассказ гида, ответы Claude, предупреждения о камерах. Фразы звучат по очереди.
/// В Lab длинные тексты озвучивает облачный голос (Google или OpenAI, «Авто → Голос»); без ключа или связи —
/// лучший установленный голос iPhone. Предупреждения о камерах всегда звучат голосом iPhone: без задержки сети.
final class Speaker: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = Speaker()

    private struct Item {
        let id = UUID()
        let text: String
        let cloud: Bool
        let done: (() -> Void)?
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var queue: [Item] = []
    private var current: Item?
    private var systemUtterance: AVSpeechUtterance?
    private var player: AVAudioPlayer?
    private var playContinuation: CheckedContinuation<Bool, Never>?
    private var cloudTask: Task<Void, Never>?
    private var paused = false

    /// Последняя ошибка облачного голоса (для экрана «Голос»); nil — всё в порядке.
    private(set) var lastCloudProblem: String?

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool { current != nil }

    /// Произнести по-русски; `done` вызывается, когда фраза договорена или прервана.
    /// `cloud: false` — только голос iPhone (короткие срочные фразы).
    func say(_ text: String, cloud: Bool = true, done: (() -> Void)? = nil) {
        onMain {
            self.queue.append(Item(text: text, cloud: cloud, done: done))
            if self.current == nil { self.next() }
        }
    }

    func stop() {
        onMain {
            let dropped = (self.current.map { [$0] } ?? []) + self.queue
            self.queue = []
            self.current = nil
            self.cloudTask?.cancel()
            self.cloudTask = nil
            self.player?.stop()
            self.player = nil
            self.playContinuation?.resume(returning: false)
            self.playContinuation = nil
            self.systemUtterance = nil
            self.synthesizer.stopSpeaking(at: .immediate)
            self.paused = false
            self.deactivateSession()
            // Как и раньше, «прервано» сообщается чуть позже, а не внутри stop().
            DispatchQueue.main.async { dropped.forEach { $0.done?() } }
        }
    }

    /// Приостановить рассказ (уступить более важному звуку).
    func pause() {
        onMain {
            guard self.current != nil else { return }
            self.paused = true
            self.player?.pause()
            if self.synthesizer.isSpeaking { self.synthesizer.pauseSpeaking(at: .word) }
        }
    }

    /// Продолжить приостановленный рассказ.
    func resume() {
        onMain {
            guard self.paused else { return }
            self.paused = false
            self.activateSession()
            self.player?.play()
            if self.synthesizer.isPaused { self.synthesizer.continueSpeaking() }
        }
    }

    // MARK: Очередь

    private func next() {
        guard current == nil else { return }
        guard !queue.isEmpty else {
            deactivateSession()
            return
        }
        let item = queue.removeFirst()
        current = item
        paused = false
        activateSession()
        if item.cloud, VoiceSettings.cloudVoiceReady {
            playCloud(item)
        } else {
            speakSystem(item.text)
        }
    }

    private func finishCurrent() {
        guard let item = current else { return }
        current = nil
        systemUtterance = nil
        player = nil
        cloudTask = nil
        item.done?()
        next()
    }

    // MARK: Голос iPhone

    /// Лучший установленный русский голос: премиум, улучшенный, обычный. В рабочей сборке — как раньше.
    static var systemVoice: AVSpeechSynthesisVoice? {
        guard AppVariant.newInterface else { return AVSpeechSynthesisVoice(language: "ru-RU") }
        let russian = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "ru-RU" }
        return russian.max { $0.quality.rawValue < $1.quality.rawValue } ?? AVSpeechSynthesisVoice(language: "ru-RU")
    }

    private func speakSystem(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = Self.systemVoice
        systemUtterance = utterance
        synthesizer.speak(utterance)
        if paused { synthesizer.pauseSpeaking(at: .immediate) }
    }

    private func systemEnded(_ utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.systemUtterance else { return }
            self.finishCurrent()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        systemEnded(utterance)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        systemEnded(utterance)
    }

    // MARK: Облачный голос

    /// Текст режется по предложениям; следующий кусок запрашивается, пока звучит текущий.
    /// Ошибка сети или ключа — остаток договаривает голос iPhone.
    private func playCloud(_ item: Item) {
        let provider = VoiceSettings.voiceProvider
        let chunks = SpeechChunks.split(item.text, maxChars: provider == .openai ? OpenAISpeech.maxChars : GoogleSpeech.maxChars)
        let id = item.id
        func fetch(_ index: Int) -> Task<Data, Error>? {
            guard index < chunks.count else { return nil }
            let text = chunks[index]
            return Task { try await CloudVoice.synthesize(text, provider: provider) }
        }
        cloudTask = Task { @MainActor in
            var pending = fetch(0)
            var index = 0
            while let request = pending {
                let audio: Data
                do {
                    audio = try await request.value
                } catch {
                    guard self.current?.id == id, !Task.isCancelled else { return }
                    self.lastCloudProblem = "\(provider.title): \(error.localizedDescription)"
                    self.speakSystem(chunks[index...].joined(separator: " "))
                    return
                }
                guard self.current?.id == id, !Task.isCancelled else { return }
                pending = fetch(index + 1)
                let finished = await self.play(audio)
                guard finished, self.current?.id == id else {
                    pending?.cancel()
                    return
                }
                index += 1
            }
            self.lastCloudProblem = nil
            self.finishCurrent()
        }
    }

    /// Проиграть кусок MP3; false — остановлено.
    @MainActor
    private func play(_ audio: Data) async -> Bool {
        guard let player = try? AVAudioPlayer(data: audio) else { return true }
        player.delegate = self
        player.prepareToPlay()
        self.player = player
        return await withCheckedContinuation { continuation in
            self.playContinuation = continuation
            if !self.paused { player.play() }
        }
    }

    func audioPlayerDidFinishPlaying(_ finished: AVAudioPlayer, successfully flag: Bool) {
        DispatchQueue.main.async {
            guard finished === self.player else { return }
            self.player = nil
            self.playContinuation?.resume(returning: true)
            self.playContinuation = nil
        }
    }

    func audioPlayerDecodeErrorDidOccur(_ failed: AVAudioPlayer, error: Error?) {
        audioPlayerDidFinishPlaying(failed, successfully: false)
    }

    // MARK: Звуковая сессия

    private func activateSession() {
        // Пока микрофон слушает команду, звуковую сессию не трогаем.
        guard !VoiceSearch.recording else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
        try? session.setActive(true)
    }

    private func deactivateSession() {
        guard !VoiceSearch.recording else { return }
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}
