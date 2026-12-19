import Foundation

/// Законченная поездка, которая ждёт записи в журнал.
struct PendingTrip: Codable {
    /// Номер поездки — под ним она будет в журнале (`CarTrip.uid`).
    var id: String
    var draft: TripDraft
    var reason: TripEndReason
    var finishedAt: Date
    /// Показание одометра в конце поездки.
    var odoEnd: Double?
    /// Одометр уже спросили (или спрашивать не нужно). Если ответа нет дольше минуты — пишем без него.
    var odometerDone: Bool
    var attempts = 0
    var lastError: String?
    /// Цена топлива за литр на момент окончания поездки (для стоимости в истории).
    var fuelPrice: Double?

    init(draft: TripDraft, reason: TripEndReason, finishedAt: Date, needsOdometer: Bool) {
        id = draft.tripID ?? UUID().uuidString
        self.draft = draft
        self.reason = reason
        self.finishedAt = finishedAt
        odometerDone = !needsOdometer
    }

    /// Можно записывать: одометр получен или ждать его дальше нет смысла.
    func isReady(at now: Date) -> Bool {
        odometerDone || now.timeIntervalSince(finishedAt) > 60
    }
}

/// Очередь законченных поездок на диске — по файлу на поездку (B1).
///
/// Поездка попадает сюда до того, как удаляется черновик, и уходит отсюда только после того, как журнал
/// подтвердил запись. Если база не открылась или запись не удалась, поездка ждёт и записывается позже (B2).
struct TripQueue {
    let folder: URL

    init(folder: URL) {
        self.folder = folder
    }

    private func url(for id: String) -> URL {
        let safe = id.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return folder.appendingPathComponent("trip-\(safe).json")
    }

    /// Положить поездку в очередь (или обновить уже лежащую). Запись атомарная.
    func put(_ trip: PendingTrip) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(trip)
        try data.write(to: url(for: trip.id), options: .atomic)
    }

    /// Все поездки очереди по времени начала. Нечитаемые файлы не удаляются — только считаются.
    func load() -> (trips: [PendingTrip], unreadable: Int) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var trips: [PendingTrip] = []
        var unreadable = 0
        for file in files where file.lastPathComponent.hasPrefix("trip-") && file.pathExtension == "json" {
            if let data = try? Data(contentsOf: file), let trip = try? JSONDecoder().decode(PendingTrip.self, from: data) {
                trips.append(trip)
            } else {
                unreadable += 1
            }
        }
        return (trips.sorted { $0.draft.start < $1.draft.start }, unreadable)
    }

    func remove(id: String) throws {
        let file = url(for: id)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }

    /// Размер очереди на диске, байт.
    var bytes: Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

/// Журнал пробегов, куда пишутся поездки (в приложении — база SwiftData).
protocol TripJournal {
    /// Записать поездку, если поездки с таким номером ещё нет. true — записана сейчас, false — уже была.
    /// Ошибка — запись не подтверждена (поездка останется в очереди).
    func insertIfAbsent(_ record: TripRecord) throws -> Bool
}

enum TripCommit {
    enum Outcome: Equatable {
        /// Записана впервые: можно запоминать парковку и показывать уведомление.
        case inserted(TripRecord)
        /// Уже была в журнале (повторная попытка) — ничего не делаем второй раз.
        case alreadyStored
        /// Короче порога — в журнал не идёт.
        case tooShort
        /// Не записана; поездка осталась в очереди.
        case failed(String)
    }

    /// Записать поездку из очереди в журнал. Файл очереди удаляется только после подтверждённой записи.
    static func commit(_ pending: PendingTrip, queue: TripQueue, journal: TripJournal, minKm: Double) -> Outcome {
        var record = TripRecord(draft: pending.draft, uid: pending.id, odoEnd: pending.odoEnd)
        record.fuelPrice = pending.fuelPrice
        guard record.isLongEnough(minKm: minKm) else {
            try? queue.remove(id: pending.id)
            return .tooShort
        }
        do {
            let inserted = try journal.insertIfAbsent(record)
            // Если файл не удалился, следующая попытка увидит поездку в журнале и просто уберёт его.
            try? queue.remove(id: pending.id)
            return inserted ? .inserted(record) : .alreadyStored
        } catch {
            var failed = pending
            failed.attempts += 1
            failed.lastError = String(describing: error)
            try? queue.put(failed)
            return .failed(failed.lastError ?? "")
        }
    }
}
