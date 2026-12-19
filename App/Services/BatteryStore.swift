import Foundation

/// Настройки раздела «Аккумулятор» (Lab).
enum BatteryPrefs {
    static let capacityKey = "battery.capacity"
    static let ccaKey = "battery.cca"
    static let installedKey = "battery.installed"
    static let onHomeKey = "battery.onHome"
    static let offsetKey = "battery.offset"
    static let stoppedAtKey = "battery.stoppedAt"

    private static var defaults: UserDefaults { .standard }

    /// Ёмкость, А·ч (0 — не введена).
    static var capacity: Double? {
        let value = defaults.double(forKey: capacityKey)
        return value > 0 ? value : nil
    }

    /// Поправка к напряжению адаптера, В (по мультиметру на клеммах).
    static var offset: Double { defaults.double(forKey: offsetKey) }

    /// Когда остановлен двигатель — чтобы после перезапуска приложения знать, сколько машина стоит.
    static var stoppedAt: Date? {
        get {
            let value = defaults.double(forKey: stoppedAtKey)
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set { defaults.set(newValue?.timeIntervalSince1970 ?? 0, forKey: stoppedAtKey) }
    }
}

/// Журнал замеров аккумулятора (Lab): файл JSON рядом с базой приложения, не больше 3000 записей.
final class BatteryStore: ObservableObject {
    static let shared = BatteryStore()
    static let limit = 3000

    @Published private(set) var events: [BatteryEvent] = []
    /// Последнее напряжение (с поправкой) и когда оно измерено.
    @Published private(set) var liveVolts: Double?
    @Published private(set) var liveAt: Date?
    /// «Стоянка», «Зажигание включено», «Двигатель работает».
    @Published private(set) var state = ""

    private let url: URL

    private init() {
        let folder = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        url = folder.appendingPathComponent("battery-events.json")
        if let data = try? Data(contentsOf: url),
           let saved = try? JSONDecoder().decode([BatteryEvent].self, from: data) {
            events = saved
        }
    }

    func add(_ new: [BatteryEvent]) {
        guard !new.isEmpty else { return }
        onMain {
            self.events.append(contentsOf: new)
            if self.events.count > Self.limit { self.events.removeFirst(self.events.count - Self.limit) }
            self.save()
        }
    }

    func live(_ volts: Double, at date: Date, state: String) {
        onMain {
            self.liveVolts = volts
            self.liveAt = date
            if self.state != state { self.state = state }
        }
    }

    func clear() {
        onMain {
            self.events = []
            self.save()
        }
    }

    var lastRest: BatteryEvent? { events.last { $0.kind == .rest } }
    var lastCrank: BatteryEvent? { events.last { $0.kind == .crank && $0.started == true } }
    var lastCharge: BatteryEvent? { events.last { $0.kind == .charge } }

    private func save() {
        guard let data = try? JSONEncoder().encode(events) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }
}
