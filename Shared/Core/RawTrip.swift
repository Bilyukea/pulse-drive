import Foundation

/// Сырое событие поездки: то, что движок получил от адаптера, GPS и владельца.
/// `t` — секунды от начала записи.
enum RawEvent: Codable, Equatable {
    case obd(t: Double, rpm: Double?, speed: Double?, maf: Double?, coolant: Double?, fuelLevel: Double?)
    case gps(t: Double, lat: Double, lon: Double, accuracy: Double, speed: Double, altitude: Double?)
    case linkLost(t: Double)
    case startManual(t: Double)
    case stop(t: Double)

    var t: Double {
        switch self {
        case let .obd(t, _, _, _, _, _), let .gps(t, _, _, _, _, _), let .linkLost(t), let .startManual(t), let .stop(t):
            return t
        }
    }
}

/// Запись сырых данных поездки (кнопка на экране разработчика Lab).
///
/// Файл JSON Lines лежит только на телефоне: первая строка — заголовок, дальше по событию в строке.
/// Координаты из него никуда не уходят, пока владелец сам не нажмёт «Поделиться».
struct RawTripLog {
    struct Header: Codable, Equatable {
        var format = "pulse-drive-raw"
        var version = 1
        var startedAt: Date
        var app: String
    }

    var header: Header
    var events: [RawEvent]

    static func read(_ url: URL) throws -> RawTripLog {
        let text = try String(contentsOf: url, encoding: .utf8)
        let decoder = JSONDecoder()
        var lines = text.split(whereSeparator: \.isNewline).makeIterator()
        guard let first = lines.next() else { throw CocoaError(.fileReadCorruptFile) }
        let header = try decoder.decode(Header.self, from: Data(first.utf8))
        var events: [RawEvent] = []
        while let line = lines.next() {
            // Оборванная последняя строка (приложение выгрузили посреди записи) пропускается.
            if let event = try? decoder.decode(RawEvent.self, from: Data(line.utf8)) { events.append(event) }
        }
        return RawTripLog(header: header, events: events)
    }
}

/// Пишет сырые события в файл построчно. Используется только в Lab, по кнопке.
final class RawTripRecorder {
    let url: URL
    private var handle: FileHandle?
    private(set) var startedAt: Date?
    private(set) var eventCount = 0
    private let encoder = JSONEncoder()

    init(url: URL) {
        self.url = url
    }

    var isRecording: Bool { handle != nil }

    /// Начать новую запись (старая перезаписывается).
    func start(at date: Date, app: String) throws {
        stop()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let header = try encoder.encode(RawTripLog.Header(startedAt: date, app: app))
        try (header + Data("\n".utf8)).write(to: url, options: .atomic)
        handle = try FileHandle(forWritingTo: url)
        handle?.seekToEndOfFile()
        startedAt = date
        eventCount = 0
    }

    func stop() {
        try? handle?.close()
        handle = nil
    }

    /// Секунды от начала записи.
    func t(_ date: Date) -> Double { startedAt.map { date.timeIntervalSince($0) } ?? 0 }

    func append(_ event: RawEvent) {
        guard let handle, let data = try? encoder.encode(event) else { return }
        handle.write(data + Data("\n".utf8))
        eventCount += 1
    }

    var bytes: Int {
        ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0
    }
}

/// Прогон сырой записи (или событий симулятора) через движок поездки.
enum TripReplay {
    struct Result {
        var finished: [TripSimulator.Finished] = []
        /// Поездка, которая к концу записи ещё шла.
        var open: TripDraft?
        var fuelTaken = 0.0
    }

    /// События по порядку; после каждого и в паузах раз в секунду — проверка «не пора ли закрыть», как в приложении.
    static func run(_ events: [RawEvent], startedAt: Date, config: TripEngine.Config = TripEngine.Config(),
                    fuelCorrection: Double = 1) -> Result {
        var engine = TripEngine(config: config)
        var result = Result()
        var clock = events.first?.t ?? 0
        func collect(_ effects: [TripEngine.Effect]) {
            for case let .finished(draft, reason) in effects {
                result.finished.append(TripSimulator.Finished(draft: draft, reason: reason))
            }
        }
        for event in events.sorted(by: { $0.t < $1.t }) {
            while clock + 1 < event.t {
                clock += 1
                collect(engine.tick(at: startedAt.addingTimeInterval(clock)))
            }
            clock = max(clock, event.t)
            let at = startedAt.addingTimeInterval(event.t)
            switch event {
            case let .obd(_, rpm, speed, maf, coolant, fuelLevel):
                collect(engine.obd(OBDReading(rpm: rpm, speed: speed, maf: maf, coolant: coolant, fuelLevel: fuelLevel), at: at))
            case let .gps(_, lat, lon, accuracy, speed, altitude):
                collect(engine.gps(GPSFix(lat: lat, lon: lon, accuracy: accuracy, speed: speed, altitude: altitude, at: at)))
            case .linkLost:
                collect(engine.linkLost(at: at))
            case .startManual:
                collect(engine.startManual(at: at))
            case .stop:
                collect(engine.stop(at: at))
            }
            // Приложение проверяет «не пора ли закрыть» и после каждой точки GPS.
            collect(engine.tick(at: at))
            result.fuelTaken += engine.takeBurnedFuel(correction: fuelCorrection)
        }
        result.open = engine.draft
        return result
    }
}
