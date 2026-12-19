import Foundation
import SwiftData

/// По прибытии: место назначения не сохранено — «Сохранить ли новое место назначения?» голосом и окном.
/// Ответ — «да / нет» голосом или кнопкой (владелец, 19.12.2026).
enum ArrivalPrompt {
    /// Вызывается навигатором при прибытии в конечную точку.
    static func check(_ target: NavTarget) {
        DispatchQueue.main.async { MainActor.assumeIsolated { ask(target) } }
    }

    @MainActor
    private static func ask(_ target: NavTarget) {
        // К машине и в сохранённое место (ближе 75 м) — не спрашиваем.
        guard target.name != "Машина" else { return }
        let context = MainStore.shared.container.mainContext
        let places = (try? context.fetch(FetchDescriptor<SavedPlace>())) ?? []
        guard !places.contains(where: { SpeedLimits.distance($0.lat, $0.lon, target.lat, target.lon) < 75 }) else { return }
        let router = AppRouter.shared
        router.arrivalToSave = target
        Speaker.shared.say("Сохранить ли новое место назначения?") {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard router.arrivalToSave?.id == target.id else { return }
                    VoiceCommander.shared.askYesNo { answer in
                        guard router.arrivalToSave?.id == target.id, let answer else { return }
                        router.arrivalToSave = nil
                        if answer { save(target) } else { Speaker.shared.say("Хорошо, не сохраняю") }
                    }
                }
            }
        }
    }

    @MainActor
    static func save(_ target: NavTarget) {
        let context = MainStore.shared.container.mainContext
        let place = SavedPlace(name: target.name, address: "", lat: target.lat, lon: target.lon)
        place.lastUsed = Date()
        context.insert(place)
        try? context.save()
        Speaker.shared.say("Сохранено: \(target.name)")
    }
}
