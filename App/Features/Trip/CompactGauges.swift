import SwiftUI

/// Ключи настроек приборов нового интерфейса и голосовые команды для них (C2).
enum DashboardControl {
    /// Показывать ли приборы поверх карты (тот же ключ, что у кнопки в навигаторе).
    static let shownKey = "nav.gaugesShown"
    static let profileKey = "nav.profile"
    static let customKey = "nav.customGauges"
    static let defaultCustom = "rpm,instant,average"

    static var profile: GaugeProfile {
        GaugeProfile(rawValue: UserDefaults.standard.string(forKey: profileKey) ?? "") ?? .city
    }

    /// Где хранится набор приборов профиля («Свой» — под прежним ключом).
    static func key(_ profile: GaugeProfile) -> String {
        profile == .custom ? customKey : "nav.gauges.\(profile.rawValue)"
    }

    /// Набор, сохранённый владельцем; nil — набор по умолчанию.
    static func stored(_ profile: GaugeProfile) -> [DashGauge]? {
        guard let raw = UserDefaults.standard.string(forKey: key(profile)) else { return nil }
        return GaugeProfile.parseCustom(raw)
    }

    static func gauges(_ profile: GaugeProfile) -> [DashGauge] {
        profile.gauges(stored: stored(profile))
    }

    static func store(_ gauges: [DashGauge]?, for profile: GaugeProfile) {
        if let gauges {
            UserDefaults.standard.set(GaugeProfile.storeCustom(gauges), forKey: key(profile))
        } else {
            UserDefaults.standard.removeObject(forKey: key(profile))
        }
    }

    /// Голосовая команда меняет только то, что видно. Маршрут не перестраивается, сбор параметров не останавливается.
    static func apply(_ intent: DashboardIntent) {
        let defaults = UserDefaults.standard
        switch intent {
        case .hideGauges:
            defaults.set(false, forKey: shownKey)
        case .showGauges:
            defaults.set(true, forKey: shownKey)
        case .showFuel:
            if !gauges(profile).contains(where: { $0 == .average || $0 == .instant }) {
                defaults.set(GaugeProfile.city.rawValue, forKey: profileKey)
            }
            defaults.set(true, forKey: shownKey)
        case .speedOnly:
            defaults.set(GaugeProfile.minimum.rawValue, forKey: profileKey)
        case .profile(let chosen):
            defaults.set(chosen.rawValue, forKey: profileKey)
            defaults.set(true, forKey: shownKey)
        }
    }
}

extension DashGauge {
    var title: String {
        switch self {
        case .rpm: return "Обороты"
        case .instant: return "Мгновенный расход"
        case .average: return "Средний расход за поездку"
        case .liters: return "Израсходовано за поездку"
        case .cost: return "Стоимость поездки"
        case .remaining: return "Остаток топлива (расчётный)"
        case .coolant: return "Температура двигателя"
        case .load: return "Нагрузка двигателя"
        case .voltage: return "Напряжение бортовой сети"
        }
    }

    var icon: String {
        switch self {
        case .rpm: return "gauge.with.needle"
        case .instant: return "drop"
        case .average: return "drop.fill"
        case .liters: return "fuelpump"
        case .cost: return "banknote"
        case .remaining: return "fuelpump.fill"
        case .coolant: return "thermometer.medium"
        case .load: return "engine.combustion"
        case .voltage: return "bolt.car"
        }
    }

    /// Расчётная величина — показывается со знаком ≈.
    var isEstimate: Bool {
        switch self {
        case .instant, .average, .liters, .cost, .remaining: return true
        default: return false
        }
    }
}

/// Значения приборов: только свежие показания и только то, что действительно известно (C1, C2).
@MainActor
struct GaugeValues {
    let service: CarTripService
    let now: Date
    let price: Double
    let tank: Double

    private var snapshot: LiveSnapshot { service.snapshot }

    /// nil — значения нет (прибор не показывается).
    func text(_ gauge: DashGauge) -> String? {
        let s = snapshot
        switch gauge {
        case .rpm:
            return s.fresh(.rpm, now: now).map { "\(Int($0.rounded()))" }
        case .instant:
            // В снимке расход уже в литрах в час с поправкой.
            guard let liters = s.fresh(.fuelRate, now: now) else { return nil }
            if let speed = s.fresh(.speed, now: now), speed >= 10 { return "≈\((liters / speed * 100).short) л/100" }
            return "≈\(liters.short) л/ч"
        case .average:
            guard let liters = service.liveFuelLiters, service.liveDistanceKm >= 0.3 else { return nil }
            return "≈\((liters / service.liveDistanceKm * 100).short) л/100"
        case .liters:
            return service.liveFuelLiters.map { "≈\($0.short) л" }
        case .cost:
            guard let liters = service.liveFuelLiters, price > 0 else { return nil }
            return "≈\((liters * price).short) zł"
        case .remaining:
            return tank > 0 ? "≈\(tank.short) л" : nil
        case .coolant:
            return s.fresh(.coolant, now: now).map { "\(Int($0.rounded()))°" }
        case .load:
            return s.fresh(.load, now: now).map { "\(Int($0.rounded())) %" }
        case .voltage:
            return s.fresh(.voltage, now: now).map { "\($0.short) В" }
        }
    }

    var available: Set<DashGauge> { Set(DashGauge.allCases.filter { text($0) != nil }) }

    func warning(_ gauge: DashGauge) -> Bool {
        let s = snapshot
        switch gauge {
        case .coolant: return (s.fresh(.coolant, now: now) ?? 0) >= 105
        case .voltage: return s.fresh(.voltage, now: now).map { $0 < 11.8 || $0 > 15 } ?? false
        case .remaining: return tank > 0 && tank < 7
        default: return false
        }
    }
}

/// Компактная группа приборов поверх карты навигатора одной плашкой (C2); сколько угодно значений —
/// не поместились, плашка прокручивается вбок.
/// Скорость здесь не показывается — она одна, в нижней строке навигатора.
struct CompactGaugeBar: View {
    @ObservedObject private var service = CarTripService.shared
    @AppStorage(DashboardControl.profileKey) private var profileRaw = GaugeProfile.city.rawValue
    @AppStorage(DashboardControl.customKey) private var customRaw = DashboardControl.defaultCustom
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tank = 0.0
    /// Свёрнуто у близкого манёвра.
    var collapsed: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let values = GaugeValues(service: service, now: timeline.date, price: price, tank: tank)
            let profile = GaugeProfile(rawValue: profileRaw) ?? .city
            let _ = customRaw
            let shown = profile.visible(stored: DashboardControl.stored(profile), available: values.available)
            if !collapsed, !shown.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(shown, id: \.self) { gauge in
                        HStack(spacing: 4) {
                            Image(systemName: gauge.icon)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(values.text(gauge) ?? "")
                                .font(.system(size: 17, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(values.warning(gauge) ? Color.red : Color.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(gauge.title): \(values.text(gauge) ?? "")")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                }
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                .fixedSize(horizontal: shown.count <= 3, vertical: true)
                .background(.regularMaterial, in: Capsule())
                .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: collapsed)
    }
}

/// Выбор профиля приборов и состава «Своего» (C2). Профиль меняет только вид — новый маршрут не строится.
struct GaugeProfilePicker: View {
    @AppStorage(DashboardControl.profileKey) private var profileRaw = GaugeProfile.city.rawValue
    @AppStorage(DashboardControl.customKey) private var customRaw = DashboardControl.defaultCustom
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tank = 0.0
    @Environment(\.dismiss) private var dismiss

    @State private var refresh = 0

    private var profile: GaugeProfile { GaugeProfile(rawValue: profileRaw) ?? .city }
    private var current: [DashGauge] {
        let _ = refresh
        let _ = customRaw
        return DashboardControl.gauges(profile)
    }

    private func save(_ list: [DashGauge]) {
        DashboardControl.store(list, for: profile)
        if profile == .custom { customRaw = GaugeProfile.storeCustom(list) }
        refresh += 1
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("Профиль", selection: $profileRaw) {
                        ForEach(GaugeProfile.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    .pickerStyle(.segmented)
                    Text(current.isEmpty ? "Только скорость в нижней строке" : current.map(\.title).joined(separator: " · "))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } footer: {
                    Text("Приборов сколько угодно; не поместились в строку — она прокручивается. Прибор без данных не показывается. Скрытый прибор продолжает собирать данные.")
                }
                Section {
                    ForEach(current, id: \.self) { gauge in
                        Label(gauge.title, systemImage: gauge.icon)
                    }
                    .onMove { from, to in
                        var list = current
                        list.move(fromOffsets: from, toOffset: to)
                        save(list)
                    }
                    .onDelete { offsets in
                        var list = current
                        list.remove(atOffsets: offsets)
                        save(list)
                    }
                    let missing = DashGauge.allCases.filter { !current.contains($0) }
                    if !missing.isEmpty {
                        Menu {
                            ForEach(missing, id: \.self) { gauge in
                                Button { save(current + [gauge]) } label: {
                                    Label(gauge.title, systemImage: gauge.icon)
                                }
                            }
                        } label: {
                            Label("Добавить прибор", systemImage: "plus.circle")
                        }
                    }
                    if DashboardControl.stored(profile) != nil, profile != .custom {
                        Button("Вернуть набор по умолчанию") {
                            DashboardControl.store(nil, for: profile)
                            refresh += 1
                        }
                    }
                } header: {
                    Text("Профиль «\(profile.title)» — порядок и состав")
                } footer: {
                    Text("Порядок меняется перетаскиванием (кнопка «Изменить»). У каждого профиля свой набор.")
                }
                Section {
                    LabeledContent("Цена топлива, zł за литр") {
                        TextField("6,20", value: $price, format: .number)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                    LabeledContent("В баке сейчас, л") {
                        TextField("50", value: $tank, format: .number.precision(.fractionLength(0...1)))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .frame(width: 90)
                    }
                } footer: {
                    Text("Остаток расчётный: введите литры после заправки — дальше он убывает по оценке расхода. Без него прибор «остаток» не показывается.")
                }
            }
            .navigationTitle("Приборы")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
    }
}
