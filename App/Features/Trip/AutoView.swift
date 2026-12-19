import SwiftUI
import SwiftData

/// Вкладка «Авто» нового интерфейса (D): сводка и разделы вместо одного длинного экрана настроек.
struct AutoView: View {
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @AppStorage(CarPrefs.enabled) private var enabled = false
    @AppStorage(CarPrefs.carName) private var carName = CarPrefs.defaultCarName
    @AppStorage(CarPrefs.fuelPrice) private var price = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tank = 0.0
    @AppStorage(OBDLink.adapterNameKey) private var adapterName = ""
    @State private var gaugesShown = false

    var body: some View {
        Form {
            Section {
                TextField("Название машины", text: $carName)
                LabeledContent("Адаптер", value: adapterName.isEmpty ? "не сопряжён" : adapterName)
                LabeledContent("Связь", value: link.isReady ? "на связи" : (link.bluetoothProblem ?? "нет"))
                LabeledContent("Автозапись", value: enabled ? "включена" : "выключена")
                LabeledContent("В баке (расчёт)", value: tank > 0 ? "≈\(tank.short) л" : "не введено")
                LabeledContent("Цена топлива", value: price > 0 ? "\(price.short) zł/л" : "не введена")
                if service.pendingTrips > 0 {
                    LabeledContent("Ждут записи в журнал", value: "\(service.pendingTrips)")
                }
            } header: {
                Text("Сводка")
            }

            Section {
                ForEach([CarSettingsView.Page.recording, .fuel, .voice, .diagnostics], id: \.self) { page in
                    NavigationLink { CarSettingsView(page: page) } label: {
                        Label(page.title, systemImage: page.icon)
                    }
                }
                NavigationLink { FuelView() } label: {
                    Label("Топливо", systemImage: "fuelpump")
                }
                NavigationLink { BatteryView() } label: {
                    Label("Аккумулятор", systemImage: "minus.plus.batteryblock")
                }
                Button {
                    gaugesShown = true
                } label: {
                    Label("Приборы в навигаторе", systemImage: "gauge.with.dots.needle.67percent")
                }
            } header: {
                Text("Разделы")
            }

            Section {
                NavigationLink { PrivacyView() } label: {
                    Label("Конфиденциальность", systemImage: "hand.raised")
                }
                NavigationLink { RouteQuotaView() } label: {
                    Label("Маршруты Google: счётчик и вызовы", systemImage: "chart.bar")
                }
                NavigationLink { CarSettingsView(page: .advanced) } label: {
                    Label(CarSettingsView.Page.advanced.title, systemImage: CarSettingsView.Page.advanced.icon)
                }
            } footer: {
                Text("В «Расширенных» — пробуждение при пуске двигателя и консоль команд адаптера.")
            }
        }
        .navigationTitle("Авто")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $gaugesShown) {
            GaugeProfilePicker().presentationDetents([.medium, .large])
        }
    }
}

/// Конфиденциальность (D): поставщики, назначение, данные; выключатели внешних функций.
struct PrivacyView: View {
    @State private var refresh = 0

    var body: some View {
        Form {
            Section {
                ForEach(PrivacySettings.Feature.allCases) { feature in
                    VStack(alignment: .leading, spacing: 4) {
                        Toggle(feature.title, isOn: Binding(
                            get: { _ = refresh; return PrivacySettings.isEnabled(feature) },
                            set: { UserDefaults.standard.set($0, forKey: feature.rawValue); refresh += 1 }))
                        Text(feature.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
            } header: {
                Text("Можно выключить")
            } footer: {
                Text("Выключенный сервис не вызывается. Запись поездок, журнал, парковка и разбор команд правилами на телефоне продолжают работать.")
            }
            Section("Нужны для основных функций") {
                ForEach(PrivacySettings.required, id: \.name) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.name).font(.subheadline.weight(.semibold))
                        Text("Зачем: \(item.purpose)").font(.caption)
                        Text("Что получает: \(item.data)").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Остаётся на телефоне") {
                Text("Журнал поездок, треки, парковки, сырые записи поездок Lab, отчёты диагностики. Наружу — только кнопкой «Поделиться».")
                    .font(.footnote)
            }
        }
        .navigationTitle("Конфиденциальность")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Маршруты Google (D, «Квоты»): локальный счётчик, вызовы SDK и журнал. Тарификация — только в консоли Google Cloud.
struct RouteQuotaView: View {
    var body: some View {
        let log = GoogleNav.routeLog
        let today = log.day(Date())
        Form {
            Section {
                LabeledContent("Счётчик приложения", value: "\(GoogleNav.routesToday) из \(GoogleNav.dailyLimit)")
                LabeledContent("Построений маршрута (SDK)", value: "\(today.sdkCalls), успешно \(today.succeeded)")
                LabeledContent("Отказано без вызова", value: "\(today.refused)")
                LabeledContent("Сеансов навигатора", value: "\(today.sessions)")
            } header: {
                Text("Сегодня")
            } footer: {
                Text("Фактическую тарификацию приложение не видит — она в консоли Google Cloud. Счётчик растёт при каждом построении: начало, перестроение, заезд по пути, отмена заезда. Повторное «Поехали» в ту же точку, сворачивание навигатора, смена приборов и открытие настроек маршрут не строят.")
            }
            Section("Последние вызовы") {
                if log.calls.isEmpty {
                    Text("Пока пусто").foregroundStyle(.secondary)
                }
                ForEach(Array(log.calls.suffix(40).reversed().enumerated()), id: \.offset) { _, call in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(call.at.formatted(date: .abbreviated, time: .shortened)) · \(Self.reason(call.reason))")
                            .font(.subheadline)
                        Text("сеанс \(call.session) · \(call.result) · \(call.counted ? "+1 → \(call.countAfter)" : "без счёта")")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("Маршруты Google")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func reason(_ reason: RouteCall.Reason) -> String {
        switch reason {
        case .start: return "начало маршрута"
        case .reroute: return "новый пункт назначения"
        case .addStop: return "заезд по пути"
        case .removeStop: return "отмена заезда"
        }
    }
}

/// Диагностика (D): какие параметры машина заявила и какие реально прочитаны; обезличенный отчёт.
struct DiagnosticsView: View {
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @State private var reportFile: ExportFile?

    private static let liveParams: [(LiveParam, Int)] = [
        (.rpm, 0x0C), (.speed, 0x0D), (.fuelRate, 0x10), (.coolant, 0x05), (.fuelLevel, 0x2F), (.load, 0x04), (.voltage, 0x42),
    ]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 2)) { timeline in
            let lines = Self.lines(service: service, now: timeline.date)
            Form {
                Section {
                    LabeledContent("Адаптер", value: link.adapterVersion.isEmpty ? "—" : link.adapterVersion)
                    LabeledContent("Связь", value: link.isReady ? "на связи" : "нет")
                } footer: {
                    Text("IOS-Vlink, ELM327 v2.2 — это строки, которыми адаптер себя называет; марка микросхемы по ним не определяется.")
                }
                Section {
                    ForEach(lines, id: \.pid) { line in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.name).font(.subheadline)
                                Text("PID \(line.pid) · \(line.declared ? "заявлен" : "не заявлен") · источник: адаптер")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            VStack(alignment: .trailing, spacing: 2) {
                                Text(line.value.map { "\($0.short) \(line.unit)" } ?? "—").font(.subheadline.monospacedDigit())
                                Text(Self.status(line)).font(.caption).foregroundStyle(line.read ? Color.secondary : Color.orange)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                } header: {
                    Text("Прочитано")
                }
                Section {
                    let declared = service.supported.sorted()
                    if declared.isEmpty {
                        Text("Машина ещё не отвечала на запрос списка PID.").foregroundStyle(.secondary)
                    }
                    ForEach(declared, id: \.self) { pid in
                        LabeledContent("PID \(DiagnosticsReport.pidHex(pid))", value: DiagnosticsReport.pidNames[pid]?.0 ?? "—")
                    }
                } header: {
                    Text("Заявлено машиной (\(service.supported.count))")
                }
                Section {
                    Button {
                        reportFile = Self.export(service: service, link: link, lines: lines)
                    } label: {
                        Label("Отчёт для разбора (без VIN и координат)", systemImage: "square.and.arrow.up")
                    }
                } footer: {
                    Text("В отчёте нет VIN, координат, ключей и идентификаторов телефона. Команды сна и параметры блоков здесь не меняются.")
                }
            }
        }
        .navigationTitle("Диагностика")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $reportFile) { ShareSheet(items: [$0.url]) }
    }

    static func lines(service: CarTripService, now: Date) -> [DiagnosticsReport.PIDLine] {
        let snapshot = service.snapshot
        return liveParams.map { param, pid in
            let info = DiagnosticsReport.pidNames[pid] ?? ("PID", "")
            let age = snapshot.age(param, now: now)
            let fresh = snapshot.fresh(param, now: now)
            return DiagnosticsReport.PIDLine(pid: DiagnosticsReport.pidHex(pid), name: info.0,
                                             declared: service.supported.contains(pid), read: age != nil,
                                             value: fresh ?? snapshot.values[param], unit: param == .fuelRate ? "л/ч" : info.1,
                                             ageSeconds: age)
        }
    }

    static func status(_ line: DiagnosticsReport.PIDLine) -> String {
        guard let age = line.ageSeconds else { return "не прочитан" }
        return "\(TripHomeView.age(age)) назад"
    }

    @MainActor
    static func export(service: CarTripService, link: OBDLink, lines: [DiagnosticsReport.PIDLine]) -> ExportFile? {
        guard let data = try? DiagnosticsReport.make(
            appVersion: AppVariant.version, adapterID: link.adapterVersion,
            protocolName: UserDefaults.standard.string(forKey: CarPrefs.busProtocol) ?? "—",
            declared: service.supported, lines: lines, log: link.log) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-drive-diagnostics.json")
        return (try? data.write(to: url, options: .atomic)) != nil ? ExportFile(url: url) : nil
    }
}
