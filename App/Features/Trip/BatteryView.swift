import SwiftUI
import Charts

/// Подписи и цвета раздела «Аккумулятор».
enum BatteryText {
    static func volts(_ value: Double, digits: Int = 2) -> String {
        value.formatted(.number.precision(.fractionLength(digits))) + " В"
    }

    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded())) %"
    }

    static func color(_ verdict: BatteryMath.Verdict) -> Color {
        switch verdict {
        case .good: return .green
        case .attention: return .orange
        case .bad: return .red
        }
    }

    static func hours(_ value: Double) -> String {
        value < 24 ? "\(Int(value.rounded())) ч" : "\((value / 24).formatted(.number.precision(.fractionLength(1)))) сут"
    }

    /// Общая оценка: худшее из последних замеров и возраста, с причинами.
    static func overall(store: BatteryStore, capacity: Double?, installed: Date?) -> (BatteryMath.Verdict, [String])? {
        var verdicts: [(BatteryMath.Verdict, String)] = []
        if let rest = store.lastRest {
            let verdict = BatteryMath.restVerdict(volts: rest.volts)
            if verdict != .good {
                verdicts.append((verdict, "заряд на стоянке ≈\(percent(BatteryMath.stateOfCharge(restVolts: rest.volts)))"))
            } else {
                verdicts.append((.good, ""))
            }
        }
        if let crank = store.lastCrank, let low = crank.minVolts {
            let verdict = BatteryMath.crankVerdict(minVolts: low, temperature: crank.temperature)
            verdicts.append((verdict, verdict == .good ? "" : "провал при пуске до \(volts(low, digits: 1))"))
        }
        if let trend = BatteryAnalysis.crankTrend(store.events), trend.change > 0.15 {
            verdicts.append((trend.change > 0.3 ? .bad : .attention,
                             "провал при пуске вырос на \(percent(trend.change * 100))"))
        }
        if let drain = BatteryAnalysis.drain(store.events, capacity: capacity), let milliamps = drain.milliamps {
            let verdict = BatteryMath.drainVerdict(milliamps: milliamps)
            verdicts.append((verdict, verdict == .good ? "" : "утечка на стоянке ≈\(Int(milliamps.rounded())) мА"))
        }
        if let charge = store.lastCharge {
            let verdict = BatteryMath.chargeVerdict(volts: charge.volts)
            verdicts.append((verdict, verdict == .good ? "" : "напряжение зарядки \(volts(charge.volts, digits: 1))"))
        }
        if let installed {
            let years = Date().timeIntervalSince(installed) / (365.25 * 86400)
            if years >= 5 { verdicts.append((years >= 7 ? .bad : .attention, "возраст \(Int(years)) лет")) }
        }
        guard !verdicts.isEmpty else { return nil }
        let rank: (BatteryMath.Verdict) -> Int = { $0 == .bad ? 2 : ($0 == .attention ? 1 : 0) }
        let worst = verdicts.map { $0.0 }.max { rank($0) < rank($1) } ?? .good
        return (worst, verdicts.map { $0.1 }.filter { !$0.isEmpty })
    }

    static func title(_ verdict: BatteryMath.Verdict) -> String {
        switch verdict {
        case .good: return "В порядке"
        case .attention: return "Обратите внимание"
        case .bad: return "Проверьте аккумулятор"
        }
    }
}

/// Вкладка «Авто» → «Аккумулятор» (Lab): оценки по напряжению — заряд, пуск, стоянка, зарядка.
struct BatteryView: View {
    @ObservedObject private var store = BatteryStore.shared
    @AppStorage(BatteryPrefs.capacityKey) private var capacity = 0.0
    @AppStorage(BatteryPrefs.ccaKey) private var cca = 0.0
    @AppStorage(BatteryPrefs.installedKey) private var installed = 0.0
    @AppStorage(BatteryPrefs.onHomeKey) private var onHome = false
    @AppStorage(BatteryPrefs.offsetKey) private var offset = 0.0
    @State private var confirmClear = false

    private var installedDate: Date? { installed > 0 ? Date(timeIntervalSince1970: installed) : nil }
    private var capacityValue: Double? { capacity > 0 ? capacity : nil }

    var body: some View {
        Form {
            summarySection
            crankSection
            parkingSection
            chargeSection
            batterySection
            Section {
                Toggle("Показывать на главном экране", isOn: $onHome)
            } footer: {
                Text("Карточка с зарядом и последним пуском на экране «Поездка», когда машина стоит.")
            }
            Section {
                NavigationLink { BatteryLogView() } label: {
                    LabeledContent("Журнал замеров", value: "\(store.events.count)")
                }
                Button("Очистить журнал", role: .destructive) { confirmClear = true }
                    .disabled(store.events.isEmpty)
            } footer: {
                Text("Замеры идут сами, пока адаптер на связи: на стоянке приложение читает только напряжение — его "
                     + "измеряет адаптер, машина при этом не задействована; в шину — короткая проверка раз в 20–60 секунд, "
                     + "при включённом зажигании — раз в 2 секунды. Всё это оценки по напряжению: тока и ёмкости машина "
                     + "не сообщает. Точный износ покажет нагрузочный тестер или тестер проводимости в сервисе.")
            }
        }
        .navigationTitle("Аккумулятор")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Удалить все замеры аккумулятора?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) { store.clear() }
        }
    }

    // MARK: Сводка

    @ViewBuilder
    private var summarySection: some View {
        Section {
            if let overall = BatteryText.overall(store: store, capacity: capacityValue, installed: installedDate) {
                let verdict = overall.0
                let reasons = overall.1
                VStack(alignment: .leading, spacing: 4) {
                    Label(BatteryText.title(verdict), systemImage: verdict == .good ? "checkmark.seal" : "exclamationmark.triangle")
                        .font(.headline)
                        .foregroundStyle(BatteryText.color(verdict))
                    if !reasons.isEmpty {
                        Text(reasons.joined(separator: "; ")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
            }
            if let volts = store.liveVolts, let at = store.liveAt {
                LabeledContent("Напряжение", value: BatteryText.volts(volts))
                Text("\(store.state) · \(TripHomeView.age(Date().timeIntervalSince(at))) назад")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                LabeledContent("Напряжение", value: "нет данных")
            }
            if let rest = store.lastRest {
                let soc = BatteryMath.stateOfCharge(restVolts: rest.volts)
                LabeledContent("Заряд (оценка)") {
                    Text("≈" + BatteryText.percent(soc))
                        .foregroundStyle(BatteryText.color(BatteryMath.restVerdict(volts: rest.volts)))
                }
                Text("По напряжению покоя \(BatteryText.volts(rest.volts)) после \(BatteryText.hours(rest.hoursParked ?? 0)) стоянки, "
                     + rest.date.formatted(.dateTime.day().month().hour().minute()) + ".")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Заряд появится после двух часов стоянки с адаптером на связи.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Сейчас")
        }
    }

    // MARK: Пуск

    @ViewBuilder
    private var crankSection: some View {
        let cranks = BatteryAnalysis.usable(store.events)
        Section {
            if let crank = store.lastCrank, let low = crank.minVolts {
                let verdict = BatteryMath.crankVerdict(minVolts: low, temperature: crank.temperature)
                LabeledContent("Под стартером") {
                    Text(BatteryText.volts(low)).foregroundStyle(BatteryText.color(verdict))
                }
                Text("До пуска \(BatteryText.volts(crank.volts)), провал \(BatteryText.volts(crank.volts - low))"
                     + (crank.temperature.map { ", \(Int($0.rounded())) °C" } ?? "")
                     + ". Граница исправного при этой температуре — \(BatteryText.volts(BatteryMath.crankLimit(temperature: crank.temperature), digits: 1)). "
                     + crank.date.formatted(.dateTime.day().month().hour().minute()))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Пуск ловится, если адаптер уже на связи, когда поворачиваете ключ.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let trend = BatteryAnalysis.crankTrend(store.events) {
                let change = trend.change * 100
                LabeledContent("Износ (рост провала)") {
                    Text(abs(change) < 5 ? "без изменений" : (change > 0 ? "+" : "−") + BatteryText.percent(abs(change)))
                        .foregroundStyle(change > 30 ? Color.red : (change > 15 ? Color.orange : Color.primary))
                }
                Text("Провал при пуске растёт вместе с внутренним сопротивлением, когда аккумулятор стареет. Сравниваются "
                     + "первые и последние четыре пуска при \(trend.band) (всего \(trend.count)); это рост с начала наблюдений, "
                     + "а не от нового аккумулятора.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                let needed = BatteryAnalysis.cranksNeeded(store.events)
                Text("Оценка износа появится после ещё \(needed) \(Self.cranksWord(needed)) при похожей температуре.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if cranks.count >= 2 {
                Chart {
                    ForEach(cranks) { crank in
                        PointMark(x: .value("Дата", crank.date), y: .value("Под стартером", crank.minVolts ?? 0))
                            .foregroundStyle(BatteryText.color(BatteryMath.crankVerdict(minVolts: crank.minVolts ?? 0,
                                                                                        temperature: crank.temperature)))
                    }
                    RuleMark(y: .value("Граница", 9.6))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                        .foregroundStyle(.red.opacity(0.6))
                }
                .chartYScale(domain: 8...13)
                .frame(height: 160)
            }
        } header: {
            Text("Пуск двигателя")
        }
    }

    private static func cranksWord(_ count: Int) -> String {
        let tail = count % 100
        if (11...14).contains(tail) { return "пусков" }
        switch count % 10 {
        case 1: return "пуска"
        case 2, 3, 4: return "пусков"
        default: return "пусков"
        }
    }

    // MARK: Стоянка

    @ViewBuilder
    private var parkingSection: some View {
        let rests = store.events.filter { $0.kind == .rest && $0.date > Date().addingTimeInterval(-14 * 86400) }
        Section {
            if let drain = BatteryAnalysis.drain(store.events, capacity: capacityValue) {
                LabeledContent("Разряд", value: "≈" + BatteryText.percent(drain.percentPerDay) + " в сутки")
                if let milliamps = drain.milliamps, let ampHours = drain.ampHoursPerDay {
                    LabeledContent("Утечка (оценка)") {
                        Text("≈\(Int(milliamps.rounded())) мА · \(ampHours.formatted(.number.precision(.fractionLength(1)))) А·ч/сут")
                            .foregroundStyle(BatteryText.color(BatteryMath.drainVerdict(milliamps: milliamps)))
                    }
                } else {
                    Text("Введите ёмкость аккумулятора ниже — покажу ток утечки.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Text("По замерам покоя за \(BatteryText.hours(drain.hours)) стоянки с "
                     + drain.start.formatted(.dateTime.day().month().hour().minute())
                     + ": \(BatteryText.volts(drain.fromVolts)) → \(BatteryText.volts(drain.toVolts)). Обычная утечка "
                     + "машины — до 50 мА; адаптер без засыпания добавляет свои десятки миллиампер.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Нужна стоянка не меньше 10 часов с адаптером на связи (замеры покоя считаются с 4-го часа).")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if rests.count >= 2 {
                Chart {
                    ForEach(rests) { rest in
                        LineMark(x: .value("Дата", rest.date), y: .value("Покой", rest.volts))
                        PointMark(x: .value("Дата", rest.date), y: .value("Покой", rest.volts))
                            .symbolSize(12)
                    }
                }
                .chartYScale(domain: 11.8...13)
                .frame(height: 140)
            }
        } header: {
            Text("Стоянка")
        }
    }

    // MARK: Зарядка

    @ViewBuilder
    private var chargeSection: some View {
        Section {
            if let charge = store.lastCharge {
                LabeledContent("Напряжение зарядки") {
                    Text(BatteryText.volts(charge.volts))
                        .foregroundStyle(BatteryText.color(BatteryMath.chargeVerdict(volts: charge.volts)))
                }
                Text("Через 2–10 минут после пуска; норма 13,5–14,9 В. Это проверка генератора, а не аккумулятора. "
                     + charge.date.formatted(.dateTime.day().month().hour().minute()))
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Появится после первой поездки дольше 10 минут.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("Зарядка")
        }
    }

    // MARK: Аккумулятор

    @ViewBuilder
    private var batterySection: some View {
        Section {
            LabeledContent("Ёмкость, А·ч") {
                TextField("например 45", value: $capacity, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
            }
            LabeledContent("Пусковой ток (EN), А") {
                TextField("например 400", value: $cca, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
            }
            Toggle("Знаю дату установки", isOn: Binding(
                get: { installed > 0 },
                set: { installed = $0 ? Date().timeIntervalSince1970 : 0 }))
            if installed > 0 {
                DatePicker("Установлен", selection: Binding(
                    get: { Date(timeIntervalSince1970: installed) },
                    set: { installed = $0.timeIntervalSince1970 }), in: ...Date(), displayedComponents: .date)
                let years = Date().timeIntervalSince1970 - installed
                Text("Возраст \((years / (365.25 * 86400)).formatted(.number.precision(.fractionLength(1)))) года; "
                     + "свинцовые аккумуляторы обычно служат 4–6 лет.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Stepper(value: $offset, in: -1...1, step: 0.05) {
                LabeledContent("Поправка напряжения",
                               value: (offset >= 0 ? "+" : "") + offset.formatted(.number.precision(.fractionLength(2))) + " В")
            }
        } header: {
            Text("Аккумулятор")
        } footer: {
            Text("Поправка: если мультиметр на клеммах при заглушённом двигателе показывает не то, что приложение, "
                 + "введите разницу (на разъёме OBD обычно на 0,1–0,2 В меньше). Пусковой ток — для справки, "
                 + "его указывают на наклейке.")
        }
    }
}

/// Все замеры аккумулятора, новые сверху.
struct BatteryLogView: View {
    @ObservedObject private var store = BatteryStore.shared

    var body: some View {
        List(Array(store.events.reversed())) { event in
            VStack(alignment: .leading, spacing: 2) {
                Text(title(event)).font(.subheadline.monospacedDigit())
                Text(event.date.formatted(.dateTime.day().month().hour().minute().second()))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .overlay {
            if store.events.isEmpty { Text("Замеров пока нет").foregroundStyle(.secondary) }
        }
        .navigationTitle("Журнал замеров")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func title(_ event: BatteryEvent) -> String {
        switch event.kind {
        case .rest:
            return "Покой \(BatteryText.volts(event.volts)) · стоянка \(BatteryText.hours(event.hoursParked ?? 0))"
        case .crank:
            let low = event.minVolts.map { BatteryText.volts($0) } ?? "—"
            let temp = event.temperature.map { " · \(Int($0.rounded())) °C" } ?? ""
            let result = event.started == true ? "" : " · не завёлся"
            return "Пуск \(BatteryText.volts(event.volts)) → \(low) · \(event.samples ?? 0) замеров\(temp)\(result)"
        case .charge:
            return "Зарядка \(BatteryText.volts(event.volts))"
        }
    }
}

/// Карточка на главном экране (если включена в разделе «Аккумулятор»).
struct BatteryHomeCard: View {
    @ObservedObject private var store = BatteryStore.shared

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Label("Аккумулятор", systemImage: "minus.plus.batteryblock").font(.headline)
                Text(line).font(.subheadline.monospacedDigit())
                if let overall = BatteryText.overall(store: store, capacity: BatteryPrefs.capacity, installed: nil),
                   overall.0 != .good {
                    Text(BatteryText.title(overall.0)).font(.caption).foregroundStyle(BatteryText.color(overall.0))
                }
            }
            Spacer()
            Image(systemName: "chevron.right").foregroundStyle(.secondary)
        }
    }

    private var line: String {
        var parts: [String] = []
        if let rest = store.lastRest { parts.append("≈" + BatteryText.percent(BatteryMath.stateOfCharge(restVolts: rest.volts))) }
        if let volts = store.liveVolts { parts.append(BatteryText.volts(volts)) }
        if let low = store.lastCrank?.minVolts { parts.append("пуск " + BatteryText.volts(low, digits: 1)) }
        return parts.isEmpty ? "Замеров пока нет" : parts.joined(separator: " · ")
    }
}
