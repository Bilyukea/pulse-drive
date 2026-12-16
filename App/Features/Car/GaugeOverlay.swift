import SwiftUI

/// Параметр движения, который можно вывести поверх карты.
enum Gauge: String, CaseIterable, Identifiable {
    case rpm, instant, average, liters, cost, remaining, coolant, load, voltage

    var id: String { rawValue }

    /// Название — только для меню выбора; на карте параметры идут без подписей.
    var title: String {
        switch self {
        case .rpm: return "Обороты"
        case .instant: return "Мгновенный расход"
        case .average: return "Средний расход за поездку"
        case .liters: return "Израсходовано за поездку, л"
        case .cost: return "Стоимость поездки"
        case .remaining: return "Остаток топлива (расчётный)"
        case .coolant: return "Температура охлаждающей жидкости"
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

    static let storageKey = "nav.gauges"
    static let defaultSelection = "rpm,instant,average,coolant"

    static func selected(_ stored: String) -> [Gauge] {
        let ids = Set(stored.split(separator: ",").map(String.init))
        return allCases.filter { ids.contains($0.rawValue) }
    }
}

/// Столбик параметров поверх карты: значок и значение, без подписей.
struct GaugeOverlay: View {
    @ObservedObject private var service = CarTripService.shared
    @AppStorage(Gauge.storageKey) private var stored = Gauge.defaultSelection
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tank = 0.0

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Gauge.selected(stored)) { gauge in
                HStack(spacing: 6) {
                    Image(systemName: gauge.icon)
                        .font(.footnote.weight(.semibold))
                        .frame(width: 20)
                        .foregroundStyle(.secondary)
                    Text(value(gauge))
                        .font(.system(size: 19, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(color(gauge))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.regularMaterial, in: Capsule())
                .accessibilityLabel("\(gauge.title): \(value(gauge))")
            }
        }
    }

    private func value(_ gauge: Gauge) -> String {
        switch gauge {
        case .rpm:
            return service.liveRPM.map { "\(Int($0))" } ?? "—"
        case .instant:
            guard let rate = service.liveFuelRate else { return "—" }
            // На ходу — литры на 100 км, на месте — литры в час.
            if let speed = service.liveSpeed, speed >= 10 { return "\((rate / speed * 100).short) л/100" }
            return "\(rate.short) л/ч"
        case .average:
            guard let liters = service.liveFuelLiters, service.liveDistanceKm >= 0.3 else { return "—" }
            return "\((liters / service.liveDistanceKm * 100).short) л/100"
        case .liters:
            return service.liveFuelLiters.map { "\(Self.two($0)) л" } ?? "—"
        case .cost:
            guard let liters = service.liveFuelLiters, price > 0 else { return price > 0 ? "—" : "цена?" }
            return "\(Self.two(liters * price)) zł"
        case .remaining:
            return tank > 0 ? "\(tank.short) л" : "бак?"
        case .coolant:
            return service.liveCoolant.map { "\(Int($0))°" } ?? "—"
        case .load:
            return service.liveLoad.map { "\(Int($0.rounded())) %" } ?? "—"
        case .voltage:
            return service.liveVoltage.map { "\($0.short) В" } ?? "—"
        }
    }

    private func color(_ gauge: Gauge) -> Color {
        switch gauge {
        case .coolant: return (service.liveCoolant ?? 0) >= 105 ? .red : .primary
        case .voltage: return service.liveVoltage.map { $0 < 11.8 || $0 > 15 } == true ? .red : .primary
        case .remaining: return tank > 0 && tank < 7 ? .red : .primary
        default: return .primary
        }
    }

    private static func two(_ value: Double) -> String {
        value.formatted(.number.precision(.fractionLength(value < 10 ? 2 : 1)).locale(Locale(identifier: "ru_RU")))
    }
}

/// Меню выбора параметров (долгое нажатие на кнопку приборов), цена топлива и остаток в баке.
struct GaugePicker: View {
    @AppStorage(Gauge.storageKey) private var stored = Gauge.defaultSelection
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tank = 0.0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Показывать поверх карты") {
                    ForEach(Gauge.allCases) { gauge in
                        Toggle(isOn: binding(gauge)) {
                            Label(gauge.title, systemImage: gauge.icon)
                        }
                    }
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
                    Text("Уровень топлива машина по шине не отдаёт, поэтому остаток расчётный: введите, сколько литров в баке после заправки, — дальше он убывает по оценке расхода.")
                }
            }
            .navigationTitle("Параметры на карте")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
    }

    private func binding(_ gauge: Gauge) -> Binding<Bool> {
        Binding {
            Gauge.selected(stored).contains(gauge)
        } set: { on in
            var chosen = Set(Gauge.selected(stored))
            if on { chosen.insert(gauge) } else { chosen.remove(gauge) }
            stored = Gauge.allCases.filter(chosen.contains).map(\.rawValue).joined(separator: ",")
        }
    }
}
