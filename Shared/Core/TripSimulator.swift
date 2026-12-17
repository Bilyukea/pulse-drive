import Foundation

/// Искусственная поездка: секунда за секундой подаёт в движок ответы адаптера, точки GPS и проверки по времени.
///
/// Нужна тестам и экрану разработчика Lab. Координаты — сетка у нулевой точки (0°, 0°), машина едет на север;
/// реальных мест и поездок здесь нет.
struct TripSimulator {
    /// Что происходит с адаптером.
    enum Adapter: String, CaseIterable {
        /// На связи, двигатель работает.
        case engineRunning
        /// На связи, зажигание выключено (адаптер отвечает «нет данных»).
        case engineOff
        /// Связи нет (адаптер уснул, выпал из разъёма, Bluetooth пропал).
        case disconnected
    }

    enum Step {
        /// Ехать столько-то секунд с постоянной скоростью.
        case drive(seconds: Int, kmh: Double, adapter: Adapter = .engineRunning, gps: Bool = true)
        /// Стоять.
        case park(seconds: Int, adapter: Adapter = .engineOff, gps: Bool = true)
        /// Система выгрузила приложение на столько-то секунд; машина всё это время едет. Потом приложение
        /// запускается заново и поднимает черновик, который успело сохранить на диск.
        case appKilled(seconds: Int, kmh: Double)
        /// Владелец нажал «Начать поездку».
        case startManual
        /// Владелец нажал «Закончить».
        case stop
    }

    struct Finished {
        var draft: TripDraft
        var reason: TripEndReason
    }

    private(set) var engine: TripEngine
    private(set) var now: Date
    private(set) var finished: [Finished] = []
    /// Сколько литров движок велел списать из бака за всё время.
    private(set) var fuelTaken = 0.0
    /// Черновик в том виде, в каком он лежит на диске (последнее сохранение).
    private(set) var savedDraft: Data?
    private(set) var appRestarts = 0
    var fuelCorrection = 1.0

    private var lat = 0.0
    private var linkUp = false

    /// Метров в градусе широты на сфере, по которой считает `OBDMath.haversineKm`.
    static let metersPerDegree = 6_371_008.8 * Double.pi / 180

    init(config: TripEngine.Config = TripEngine.Config(stopTimeout: 180),
         start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        engine = TripEngine(config: config)
        now = start
    }

    /// Пробег по всем законченным поездкам, км.
    var finishedKm: Double { finished.reduce(0) { $0 + $1.draft.distanceKm } }

    mutating func run(_ steps: [Step]) {
        for step in steps { run(step) }
    }

    mutating func run(_ step: Step) {
        switch step {
        case let .drive(seconds, kmh, adapter, gps):
            for _ in 0..<seconds { second(kmh: kmh, adapter: adapter, gps: gps) }
        case let .park(seconds, adapter, gps):
            for _ in 0..<seconds { second(kmh: 0, adapter: adapter, gps: gps) }
        case let .appKilled(seconds, kmh):
            // Приложение не работает: ни событий, ни сохранений. Машина едет дальше.
            for _ in 0..<seconds { advance(kmh: kmh) }
            linkUp = false
            appRestarts += 1
            var fresh = TripEngine(config: engine.config)
            if let savedDraft, let saved = try? JSONDecoder().decode(TripDraft.self, from: savedDraft) {
                apply(fresh.resume(saved, at: now))
            }
            engine = fresh
        case .startManual:
            apply(engine.startManual(at: now))
        case .stop:
            apply(engine.stop(at: now))
        }
    }

    // MARK: - Внутреннее

    private mutating func advance(kmh: Double) {
        now = now.addingTimeInterval(1)
        lat += kmh / 3.6 / Self.metersPerDegree
    }

    private mutating func second(kmh: Double, adapter: Adapter, gps: Bool) {
        advance(kmh: kmh)
        switch adapter {
        case .engineRunning:
            linkUp = true
            let reading = OBDReading(rpm: 800 + kmh * 25, speed: kmh, maf: 2 + kmh * 0.08)
            apply(engine.obd(reading, at: now))
        case .engineOff:
            linkUp = true
            apply(engine.obd(OBDReading(), at: now))
        case .disconnected:
            if linkUp {
                linkUp = false
                apply(engine.linkLost(at: now))
            }
        }
        if gps {
            apply(engine.gps(GPSFix(lat: lat, lon: 0, accuracy: 5, speed: kmh / 3.6, altitude: 200, at: now)))
        }
        apply(engine.tick(at: now))
        fuelTaken += engine.takeBurnedFuel(correction: fuelCorrection)
    }

    private mutating func apply(_ effects: [TripEngine.Effect]) {
        for effect in effects {
            switch effect {
            case .began:
                break
            case .saveDraft:
                savedDraft = engine.draft.flatMap { try? JSONEncoder().encode($0) }
            case let .finished(draft, reason):
                finished.append(Finished(draft: draft, reason: reason))
                savedDraft = nil
            }
        }
    }
}
