import Foundation
import AVFoundation

/// Приоритет звука в Lab (этап C2): навигация → голосовая команда → экскурсовод → медиа.
///
/// Решения принимает `AudioArbiter` из PulseCore; здесь — только выполнение: пауза и продолжение рассказа гида
/// (`Speaker`) и видео (`YouTubeBrowser`). Подсказки навигатора Google звучат сами; приложение не знает
/// момента подсказки, поэтому «навигация» считается звучащей на подходе к манёвру (там же сворачиваются приборы).
/// После звонка возвращается только то, что играло до него. В рабочей сборке ничего не делает.
@MainActor
final class AudioCoordinator {
    static let shared = AudioCoordinator()

    private var arbiter = AudioArbiter()
    private var observer: NSObjectProtocol?

    private init() {
        guard AppVariant.newInterface else { return }
        observer = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            Task { @MainActor in
                guard let self else { return }
                self.perform(type == .began ? self.arbiter.interruptionBegan() : self.arbiter.interruptionEnded())
            }
        }
    }

    var isActive: Bool { AppVariant.newInterface }

    func began(_ source: AudioSource) {
        guard isActive else { return }
        perform(arbiter.began(source))
    }

    func ended(_ source: AudioSource) {
        guard isActive else { return }
        perform(arbiter.ended(source))
    }

    func stopped(_ source: AudioSource) {
        guard isActive else { return }
        perform(arbiter.stopped(source))
    }

    func pausedByOwner(_ source: AudioSource) {
        guard isActive else { return }
        arbiter.pausedByOwner(source)
    }

    func mayStart(_ source: AudioSource) -> Bool {
        !isActive || arbiter.mayStart(source)
    }

    private func perform(_ actions: [AudioArbiter.Action]) {
        for action in actions {
            switch action {
            case .pause(.media): YouTubeBrowser.shared.pause()
            case .resume(.media): YouTubeBrowser.shared.play()
            case .pause(.guide): Speaker.shared.pause()
            case .resume(.guide): Speaker.shared.resume()
            // Голосовую команду не прерываем (микрофон уже слушает), подсказки навигатора — не наши.
            case .pause(.voice), .resume(.voice), .pause(.navigation), .resume(.navigation): break
            }
        }
    }
}
