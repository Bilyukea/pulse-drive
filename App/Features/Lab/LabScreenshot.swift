import Foundation
import SwiftData

/// Снимки экрана Lab на симуляторе (этап C, приёмка): приложение запускается с аргументом
/// `-labScreenshot <состояние>` и показывает искусственные данные. Реальных мест, поездок и ключей нет.
/// В рабочей сборке и без аргумента не действует.
enum LabScreenshot {
    struct State {
        var screen: TripScreen
        var obd: Bool
        var speed: Double
        var recording: Bool
        var summary: TripSummary?
    }

    /// Состояние из аргумента запуска; nil — обычный запуск.
    static let requested: String? = {
        #if LAB
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: "-labScreenshot"), index + 1 < args.count else { return nil }
        return args[index + 1]
        #else
        return nil
        #endif
    }()

    static var isActive: Bool { requested != nil }

    /// Какое состояние вкладки «Поездка» показать принудительно (навигатор Google на симуляторе без ключа не открыть).
    static var forcedScreen: TripScreen? { state?.screen }

    static let state: State? = {
        guard let name = requested else { return nil }
        switch name {
        case "parked": return State(screen: .parked, obd: true, speed: 0, recording: false)
        case "driving": return State(screen: .driving, obd: true, speed: 57, recording: true)
        case "driving-gps": return State(screen: .driving, obd: false, speed: 48, recording: true)
        case "navigation": return State(screen: .navigation, obd: true, speed: 62, recording: true)
        case "summary": return State(screen: .summary, obd: true, speed: 0, recording: false, summary: sampleSummary())
        default: return nil
        }
    }()

    /// Итог искусственной поездки «Город» из симулятора PulseCore.
    private static func sampleSummary() -> TripSummary? {
        guard let trip = TripSimulator.run(.city).finished.first else { return nil }
        let record = TripRecord(draft: trip.draft, uid: "screenshot", odoEnd: nil)
        return TripSummary(record: record, reason: trip.reason, fuelFactor: 1, fuelPrice: 6.29, save: .saved)
    }

    /// Демо-база для снимков: одна парковка и две поездки из симулятора (координаты у точки 0°, 0°).
    @MainActor
    static func seed(into context: ModelContext) {
        guard isActive, AppVariant.isDemo,
              (try? context.fetchCount(FetchDescriptor<CarTrip>())) == 0 else { return }
        for (index, scenario) in [TripSimulator.Scenario.city, .adapterDropout].enumerated() {
            guard let trip = TripSimulator.run(scenario).finished.first else { continue }
            var record = TripRecord(draft: trip.draft, uid: "shot-\(index)", odoEnd: nil)
            let shift = -Double(index + 1) * 86_400
            record.start = Date().addingTimeInterval(shift)
            record.end = record.start.addingTimeInterval(trip.draft.lastAlive.timeIntervalSince(trip.draft.start))
            record.startPlace = index == 0 ? "Дом (пример)" : "Работа (пример)"
            record.endPlace = index == 0 ? "Рынок (пример)" : "Дом (пример)"
            let model = CarTrip(start: record.start, end: record.end)
            model.fill(from: record)
            context.insert(model)
        }
        let spot = ParkingSpot(lat: 0.01, lon: 0.01, automatic: true, date: Date().addingTimeInterval(-3 * 3600))
        spot.address = "ul. Przykładowa 1 (пример)"
        context.insert(spot)
        try? context.save()
    }
}
