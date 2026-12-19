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
    /// Почему база на устройстве не открылась; nil — открылась.
    let problem: String?

    static let schema = Schema([CarTrip.self, SavedPlace.self, ParkingSpot.self])

    /// База на устройстве. Если она не открылась (дважды), приложение работает с временной базой в памяти,
    /// но не молча (B2): `problem` показывается в журнале, а новые поездки в такую базу не пишутся —
    /// они ждут в очереди на диске (`TripQueue`) и попадут в журнал после перезапуска с исправной базой.
    static func make() -> Store {
        // Рабочая сборка — прежнее место базы; Lab — свой файл (отдельно для демо и для машины).
        let local = AppVariant.storeURL.map { ModelConfiguration(schema: schema, url: $0, cloudKitDatabase: .none) }
            ?? ModelConfiguration(schema: schema, cloudKitDatabase: .none)
        var problem = ""
        for _ in 0..<2 {
            do {
                let container = try ModelContainer(for: schema, configurations: [local])
                return Store(container: container, mode: .local, problem: nil)
            } catch {
                problem = String(describing: error)
            }
        }
        let memory = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        // В памяти контейнер создаётся всегда; если нет — это ошибка схемы, её нужно увидеть сразу.
        let container = try! ModelContainer(for: schema, configurations: [memory])
        return Store(container: container, mode: .memory, problem: problem)
    }
}

/// Журнал поездок в базе SwiftData — для записи из очереди (`TripCommit`). Вызывается на главном потоке.
struct SwiftDataJournal: TripJournal {
    enum Failure: Error, CustomStringConvertible {
        case temporaryStore

        var description: String { "база на устройстве не открылась — поездка ждёт в очереди" }
    }

    let store: Store

    func insertIfAbsent(_ record: TripRecord) throws -> Bool {
        try MainActor.assumeIsolated {
            // Во временную базу не пишем: поездка пропала бы при выходе из приложения.
            guard store.mode == .local else { throw Failure.temporaryStore }
            let context = store.container.mainContext
            let uid = record.uid
            let existing = try context.fetchCount(FetchDescriptor<CarTrip>(predicate: #Predicate { $0.uid == uid }))
            guard existing == 0 else { return false }
            let trip = CarTrip(start: record.start, end: record.end)
            trip.fill(from: record)
            context.insert(trip)
            do {
                try context.save()
            } catch {
                context.delete(trip)
                throw error
            }
            return true
        }
    }
}

enum Day {
    static func start(of date: Date = Date()) -> Date {
        Calendar.current.startOfDay(for: date)
    }
}
