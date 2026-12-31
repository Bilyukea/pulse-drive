import Foundation

/// Импорт поездок с другого телефона (владелец, 31.12.2026): первым к адаптеру подключился новый телефон,
/// а на старом те же поездки добавлены вручную. Записанная поездка заменяет поездку без записи на то же время.
enum TripImport {
    struct Item: Equatable {
        var uid: String
        var start: Date
        var end: Date
        var virtual: Bool
    }

    enum Decision: Equatable {
        /// Добавить как новую.
        case insert
        /// Такая поездка уже есть (тот же uid).
        case sameTrip
        /// На это время уже есть записанная поездка — не дублировать.
        case overlapsRecorded(String)
        /// Записанная поездка заменяет поездку без записи на то же время (uid заменяемой).
        case replacesVirtual(String)
    }

    /// Доля общего времени от более короткой из двух поездок; от половины — это та же поездка.
    static func overlap(_ a: Item, _ b: Item) -> Double {
        let common = min(a.end, b.end).timeIntervalSince(max(a.start, b.start))
        let shorter = min(a.end.timeIntervalSince(a.start), b.end.timeIntervalSince(b.start))
        guard common > 0, shorter > 0 else { return 0 }
        return common / shorter
    }

    static func decide(incoming: [Item], existing: [Item]) -> [Decision] {
        let uids = Set(existing.map(\.uid))
        return incoming.map { item in
            if uids.contains(item.uid) { return .sameTrip }
            let same = existing.filter { overlap($0, item) >= 0.5 }
            if let recorded = same.first(where: { !$0.virtual }) { return .overlapsRecorded(recorded.uid) }
            if !item.virtual, let virtual = same.first(where: \.virtual) { return .replacesVirtual(virtual.uid) }
            // Поездка без записи на время, где уже есть другая поездка без записи, — тоже дубль.
            if item.virtual, let virtual = same.first { return .overlapsRecorded(virtual.uid) }
            return .insert
        }
    }
}
