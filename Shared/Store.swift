import Foundation
import SwiftData

/// База Pulse Drive: поездки, места, парковки. Хранится на устройстве.
struct Store {
    enum Mode: String {
        case local = "На устройстве"
        case memory = "Временная (в памяти)"
    }

    let container: ModelContainer
    let mode: Mode

    static let schema = Schema([CarTrip.self, SavedPlace.self, ParkingSpot.self])

    static func make() -> Store {
        // Рабочая сборка — прежнее место базы; Lab — свой файл (отдельно для демо и для машины).
        let local = AppVariant.storeURL.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        if let container = try? ModelContainer(for: schema, configurations: [local]) {
            return Store(container: container, mode: .local)
        }
        let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        // В памяти контейнер создаётся всегда; если нет — это ошибка схемы, её нужно увидеть сразу.
        let container = try! ModelContainer(for: schema, configurations: [memory])
        return Store(container: container, mode: .memory)
    }
}

enum Day {
    static func start(of date: Date = Date()) -> Date {
        Calendar.current.startOfDay(for: date)
    }
}
