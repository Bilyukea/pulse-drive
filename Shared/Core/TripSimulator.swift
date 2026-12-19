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
    /// Сколько раз движок велел сохранить черновик.
    private(set) var draftSaves = 0
    /// Все события, поданные в движок, — в формате сырой записи (для проверки воспроизведения).
    private(set) var events: [RawEvent] = []
    let startDate: Date
    var fuelCorrection = 1.0
    /// Сохранять черновик «на диск» (в память) при каждом сохранении. Для очень длинных прогонов можно выключить:
    /// перезапуск приложения тогда не моделируется.
    var persistsDrafts = true

    private var lat = 0.0
    private var linkUp = false

    /// Метров в градусе широты на сфере, по которой считает `OBDMath.haversineKm`.
    static let metersPerDegree = 6_371_008.8 * Double.pi / 180

    init(config: TripEngine.Config = TripEngine.Config(stopTimeout: 180),
         start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        engine = TripEngine(config: config)
        now = start
        startDate = start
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
            events.append(.startManual(t: elapsed))
            apply(engine.startManual(at: now))
        case .stop:
            events.append(.stop(t: elapsed))
            apply(engine.stop(at: now))
        }
    }

    // MARK: - Внутреннее

    private var elapsed: Double { now.timeIntervalSince(startDate) }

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
            events.append(.obd(t: elapsed, rpm: reading.rpm, speed: reading.speed, maf: reading.maf, coolant: nil, fuelLevel: nil))
            apply(engine.obd(reading, at: now))
        case .engineOff:
            linkUp = true
            events.append(.obd(t: elapsed, rpm: nil, speed: nil, maf: nil, coolant: nil, fuelLevel: nil))
            apply(engine.obd(OBDReading(), at: now))
        case .disconnected:
            if linkUp {
                linkUp = false
                events.append(.linkLost(t: elapsed))
                apply(engine.linkLost(at: now))
            }
        }
        if gps {
            let fix = GPSFix(lat: lat, lon: 0, accuracy: 5, speed: kmh / 3.6, altitude: 200, at: now)
            events.append(.gps(t: elapsed, lat: fix.lat, lon: fix.lon, accuracy: fix.accuracy, speed: fix.speed, altitude: fix.altitude))
            apply(engine.gps(fix))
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
                draftSaves += 1
                if persistsDrafts { savedDraft = engine.draft.flatMap { try? JSONEncoder().encode($0) } }
            case let .finished(draft, reason):
                finished.append(Finished(draft: draft, reason: reason))
                savedDraft = nil
            }
        }
    }
}

extension TripSimulator {
    /// Готовые сценарии для экрана разработчика Lab и тестов.
    enum Scenario: String, CaseIterable, Identifiable {
        case city
        case adapterDropout
        case appRelaunch
        case manualGPS
        case walkAway

        var id: String { rawValue }

        var title: String {
            switch self {
            case .city: return "Город: 20 минут со светофорами"
            case .adapterDropout: return "Адаптер пропал на 10 минут (B4)"
            case .appRelaunch: return "Приложение выгружено в дороге (B4, B5)"
            case .manualGPS: return "Ручная запись по GPS"
            case .walkAway: return "Заглушил и ушёл пешком"
            }
        }

        /// Что должно получиться.
        var expectation: String {
            switch self {
            case .city: return "1 поездка ≈ 15 км, двигатель заглушён"
            case .adapterDropout: return "1 поездка ≈ 20 км, из них 10 км по GPS"
            case .appRelaunch: return "1 поездка ≈ 10 км, топливо списано один раз"
            case .manualGPS: return "1 поездка ≈ 6 км, закончена кнопкой"
            case .walkAway: return "1 поездка ≈ 5 км, прогулка не засчитана"
            }
        }

        var steps: [Step] {
            switch self {
            case .city:
                return [.drive(seconds: 600, kmh: 40), .park(seconds: 60, adapter: .engineRunning),
                        .drive(seconds: 600, kmh: 50), .park(seconds: 240)]
            case .adapterDropout:
                return [.drive(seconds: 300, kmh: 60), .drive(seconds: 600, kmh: 60, adapter: .disconnected),
                        .drive(seconds: 300, kmh: 60), .park(seconds: 240)]
            case .appRelaunch:
                return [.drive(seconds: 300, kmh: 60), .appKilled(seconds: 60, kmh: 60),
                        .drive(seconds: 240, kmh: 60), .park(seconds: 240)]
            case .manualGPS:
                return [.startManual, .drive(seconds: 600, kmh: 36, adapter: .disconnected),
                        .park(seconds: 60, adapter: .disconnected), .stop]
            case .walkAway:
                return [.drive(seconds: 300, kmh: 60), .park(seconds: 10),
                        .drive(seconds: 400, kmh: 5, adapter: .disconnected)]
            }
        }
    }

    /// Прогнать сценарий целиком.
    static func run(_ scenario: Scenario, config: TripEngine.Config = TripEngine.Config(stopTimeout: 180)) -> TripSimulator {
        var sim = TripSimulator(config: config)
        sim.run(scenario.steps)
        return sim
    }
}
