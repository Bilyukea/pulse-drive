import SwiftUI
import SwiftData

/// Настройки машины: адаптер OBD2, автозапуск, параметры, одометр, расход, консоль команд.
struct CarSettingsView: View {
    /// Какая часть настроек на экране: всё сразу (рабочая версия) или раздел вкладки «Авто» (Lab, этап D).
    enum Page: String, CaseIterable, Identifiable {
        case all, recording, fuel, voice, diagnostics, advanced

        var id: String { rawValue }

        var title: String {
            switch self {
            case .all: return "Машина"
            case .recording: return "Запись поездок"
            case .fuel: return "Топливо и одометр"
            case .voice: return "Голос и Siri"
            case .diagnostics: return "Диагностика"
            case .advanced: return "Расширенные"
            }
        }

        var icon: String {
            switch self {
            case .all: return "car"
            case .recording: return "record.circle"
            case .fuel: return "fuelpump"
            case .voice: return "mic"
            case .diagnostics: return "stethoscope"
            case .advanced: return "terminal"
            }
        }
    }

    var page: Page = .all

    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @Query(sort: \CarTrip.start, order: .reverse) private var trips: [CarTrip]

    @AppStorage(CarPrefs.enabled) private var enabled = false
    @AppStorage(OBDLink.adapterIDKey) private var adapterID = ""
    @AppStorage(OBDLink.adapterNameKey) private var adapterName = ""
    @AppStorage(CarPrefs.stopTimeout) private var stopTimeout = CarPrefs.defaultStopTimeout
    @AppStorage(CarPrefs.minTripMeters) private var minTripMeters = CarPrefs.defaultMinTripMeters
    @AppStorage(CarPrefs.readCoolant) private var readCoolant = true
    @AppStorage(CarPrefs.readFuel) private var readFuel = true
    @AppStorage(CarPrefs.readFuelLevel) private var readFuelLevel = true
    @AppStorage(CarPrefs.notify) private var notify = true
    @AppStorage(CarPrefs.fuelFactor) private var fuelFactor = 1.0
    @AppStorage(CarPrefs.odometerQuery) private var odometerQuery = ""
    @AppStorage(CarPrefs.odoBaseKm) private var odoBaseKm = 0.0

    @State private var realOdometer: Double?
    @State private var refuelKm: Double?
    @State private var refuelLiters: Double?
    @State private var fuelMessage = ""
    @State private var consoleCommand = ""
    @State private var consoleLog: [String] = []
    @State private var showForget = false

    private var isPaired: Bool { !adapterID.isEmpty }

    private var linkText: String {
        if let problem = link.bluetoothProblem { return problem }
        switch link.state {
        case .off: return "Связь выключена"
        case .waiting: return "Жду адаптер"
        case .preparing: return "Соединяюсь…"
        case .ready: return "На связи"
        }
    }

    var body: some View {
        Form {
            if page == .all || page == .recording {
                Section {
                    Toggle("Вести журнал пробегов", isOn: $enabled)
                        .onChange(of: enabled) { _, on in
                            if on { Task { _ = await NotificationService.requestAuthorization() } }
                            service.activate()
                        }
                    Toggle("Уведомление после поездки", isOn: $notify)
                    if page == .recording {
                        DisclosureGroup("Подробнее") { Text(Self.journalHelp).font(.footnote).foregroundStyle(.secondary) }
                    }
                } footer: {
                    if page == .all { Text(Self.journalHelp) }
                }
                adapterSection
                locationSection
            }
            if page == .all, link.isReady { liveSection }
            if page == .all || page == .fuel {
                parametersSection
                odometerSection
                fuelSection
            }
            if page == .all || page == .voice {
                voiceSection
                shortcutSection
            }
            if page == .diagnostics {
                if link.isReady { liveSection }
                Section {
                    NavigationLink { DiagnosticsView() } label: {
                        Label("Заявленные и прочитанные параметры", systemImage: "list.bullet.rectangle")
                    }
                }
            }
            if page == .all || page == .advanced {
                if link.isReady || service.wakeReport != nil { wakeSection }
                if link.isReady { consoleSection }
            }
            if page == .all || page == .diagnostics || page == .advanced {
                if isPaired || !link.log.isEmpty { diagnosticsSection }
            }
        }
        .navigationTitle(page.title)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { link.stopScan() }
        .confirmationDialog("Забыть адаптер?", isPresented: $showForget, titleVisibility: .visible) {
            Button("Забыть", role: .destructive) {
                link.forget()
                service.activate()
            }
        } message: {
            Text("Журнал перестанет записывать поездки, пока адаптер не сопрягут заново. Записанные поездки останутся.")
        }
    }

    static let journalHelp = "Приложение само замечает, что машину завели, и пишет поездку в фоне — открывать его не нужно. Важно: если смахнуть Pulse Drive из списка запущенных приложений, автозапуск перестаёт работать, пока приложение не откроют снова."

    // MARK: - Адаптер

    @ViewBuilder
    private var adapterSection: some View {
        Section {
            if isPaired {
                LabeledContent("Адаптер", value: adapterName.isEmpty ? "OBD2" : adapterName)
                LabeledContent("Состояние", value: enabled ? linkText : "Журнал выключен")
                if !link.adapterVersion.isEmpty {
                    LabeledContent("Версия", value: link.adapterVersion)
                }
                if enabled && link.state != .ready {
                    Button("Переподключить") { link.reconnect() }
                }
                Button("Забыть адаптер", role: .destructive) { showForget = true }
            } else {
                Button {
                    link.isScanning ? link.stopScan() : link.startScan()
                } label: {
                    HStack {
                        Label(link.isScanning ? "Остановить поиск" : "Найти адаптер", systemImage: "dot.radiowaves.left.and.right")
                        Spacer()
                        if link.isScanning { ProgressView() }
                    }
                }
                if let problem = link.bluetoothProblem {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
                ForEach(link.found) { candidate in
                    Button {
                        link.pair(candidate)
                        enabled = true
                        service.activate()
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(candidate.name)
                                    .fontWeight(OBDLink.looksLikeOBD(candidate.name) ? .semibold : .regular)
                                Spacer()
                                Text("\(candidate.rssi) дБм").font(.caption).foregroundStyle(.secondary)
                            }
                            if candidate.connectable == false {
                                Text("не принимает подключения — скорее всего, занят другим приложением")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if !candidate.services.isEmpty {
                                Text(candidate.services.joined(separator: ", "))
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
        } header: {
            Text("Адаптер OBD2")
        } footer: {
            Text(isPaired
                 ? "Адаптер держит одно соединение. Пока к нему подключено другое приложение (например, Infocar), Pulse Drive подключиться не сможет — закройте его."
                 : "Включите зажигание, закройте другие приложения для OBD2 (Infocar) и нажмите «Найти адаптер». Подходят адаптеры ELM327 с Bluetooth LE. Адаптеры с похожими на OBD2 названиями выделены жирным.")
        }
    }

    // MARK: - Сейчас

    @ViewBuilder
    private var liveSection: some View {
        Section("Сейчас с адаптера") {
            LabeledContent("Скорость", value: service.liveSpeed.map { "\(Int($0)) км/ч" } ?? "—")
            LabeledContent("Обороты", value: service.liveRPM.map { "\(Int($0)) об/мин" } ?? "—")
            if let coolant = service.liveCoolant {
                LabeledContent("Охлаждающая жидкость", value: "\(Int(coolant)) °C")
            }
            if let level = service.liveFuelLevel {
                LabeledContent("Уровень топлива", value: "\(Int(level.rounded())) %")
            }
            if !service.supported.isEmpty {
                LabeledContent("Машина отдаёт параметров", value: "\(service.supported.count)")
                LabeledContent("Расход воздуха (для топлива)", value: service.supported.contains(0x10) ? "есть" : "нет")
                LabeledContent("Уровень топлива", value: service.supported.contains(0x2F) ? "есть" : "нет")
            }
        }
    }

    // MARK: - Геопозиция

    @ViewBuilder
    private var locationSection: some View {
        Section {
            LabeledContent("Доступ к геопозиции", value: service.locationAccess)
            if !service.hasAlwaysLocation {
                Button("Разрешить геопозицию") { service.requestLocationAccess() }
            }
        } header: {
            Text("Маршрут")
        } footer: {
            Text("Чтобы маршрут писался при закрытом приложении, нужен доступ «Всегда». Кнопка сначала спросит доступ при использовании, вторым нажатием — «Всегда»; если запрос не появляется: Настройки → Pulse Drive → Геопозиция. Без геопозиции пробег считается только по скорости с адаптера, маршрута на карте не будет.")
        }
    }

    // MARK: - Параметры

    @ViewBuilder
    private var parametersSection: some View {
        Section {
            Toggle("Расход топлива (по расходу воздуха)", isOn: $readFuel)
            Toggle("Температура охлаждающей жидкости", isOn: $readCoolant)
            Toggle("Уровень топлива", isOn: $readFuelLevel)
            Stepper(value: $stopTimeout, in: 60...900, step: 30) {
                LabeledContent("Конец поездки через", value: CarFormat.duration(TimeInterval(stopTimeout)))
            }
            Stepper(value: $minTripMeters, in: 0...2000, step: 100) {
                LabeledContent("Не записывать короче", value: "\(minTripMeters) м")
            }
        } header: {
            Text("Что записывать")
        } footer: {
            Text("Скорость и обороты читаются всегда. Поездка заканчивается, когда двигатель не работает или адаптер не на связи дольше заданного времени; короткие остановки внутри этого времени поездку не разрывают.")
        }
    }

    // MARK: - Одометр

    @ViewBuilder
    private var odometerSection: some View {
        Section {
            if let query = CarPrefs.selectedOdometerQuery, !odometerQuery.isEmpty {
                LabeledContent("Читается с машины", value: query.title)
                Button("Не читать одометр с машины", role: .destructive) { odometerQuery = "" }
            }
            if link.isReady {
                Button {
                    service.probeOdometer()
                } label: {
                    HStack {
                        Text("Проверить, отдаёт ли машина одометр")
                        Spacer()
                        if service.isProbingOdometer { ProgressView() }
                    }
                }
                .disabled(service.isProbingOdometer)
            }
            ForEach(service.odometerProbe) { result in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(result.query.title).font(.subheadline)
                        Spacer()
                        Text(result.km.map(CarFormat.odometer) ?? "нет")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(result.km == nil ? Color.secondary : Color.green)
                    }
                    Text(result.raw).font(.caption.monospaced()).foregroundStyle(.secondary)
                    if result.km != nil, odometerQuery != result.query.id {
                        Button("Совпадает с приборкой — использовать") { odometerQuery = result.query.id }
                            .buttonStyle(.bordered)
                            .font(.footnote)
                    }
                }
            }

            if let current = CarOdometer.current(trips: trips), odoBaseKm > 0 {
                LabeledContent("Расчётный одометр", value: CarFormat.odometer(current))
                LabeledContent("Поправка", value: "×\(CarOdometer.factor.formatted(.number.precision(.fractionLength(3))))")
            }
            LabeledContent("Показание на приборке, км") {
                TextField("184500", value: $realOdometer, format: .number.grouping(.never))
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 110)
            }
            Button(odoBaseKm > 0 ? "Сверить с приборкой" : "Записать показание") {
                if let real = realOdometer, real > 0 {
                    CarOdometer.check(realKm: real, trips: trips)
                    odoBaseKm = real
                    realOdometer = nil
                }
            }
            .disabled((realOdometer ?? 0) <= 0)
        } header: {
            Text("Одометр")
        } footer: {
            Text("Стандартной командой одометр отдают только новые машины. Для Toyota есть фирменные запросы, но подтверждены они на машинах примерно с 2019 года; на более старых ответа может не быть. Проверка пробует их по очереди при включённом зажигании: если число совпало с приборкой, включите чтение. Если машина одометр не отдаёт, введите показание вручную — дальше приложение ведёт расчётный одометр по журналу, а при каждой сверке уточняет поправку.")
        }
    }

    // MARK: - Расход

    @ViewBuilder
    private var fuelSection: some View {
        Section {
            LabeledContent("Поправка к расходу", value: "×\(fuelFactor.formatted(.number.precision(.fractionLength(2))))")
            LabeledContent("Пробег между заправками, км") {
                TextField("600", value: $refuelKm, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
            }
            LabeledContent("Залито до полного, л") {
                TextField("42", value: $refuelLiters, format: .number)
                    .keyboardType(.decimalPad)
                    .multilineTextAlignment(.trailing)
                    .frame(width: 90)
            }
            Button("Уточнить по заправке") { calibrateFuel() }
                .disabled((refuelKm ?? 0) < 50 || (refuelLiters ?? 0) <= 0)
            if !fuelMessage.isEmpty {
                Text(fuelMessage).font(.footnote).foregroundStyle(.secondary)
            }
            if fuelFactor != 1 {
                Button("Сбросить поправку") {
                    fuelFactor = 1
                    fuelMessage = ""
                }
            }
        } header: {
            Text("Расход топлива")
        } footer: {
            Text("Расход — оценка: литры считаются по датчику расхода воздуха (на 14,7 г воздуха 1 г бензина, плотность 745 г/л). Чтобы приблизить её к реальности, заправьтесь до полного дважды и введите пробег между заправками и сколько залили во второй раз.")
        }
    }

    /// Сравнивает реальный расход между заправками с оценкой по последним поездкам журнала.
    private func calibrateFuel() {
        guard let km = refuelKm, let liters = refuelLiters, km >= 50, liters > 0 else { return }
        var loggedKm = 0.0
        var loggedLiters = 0.0
        for trip in trips {
            guard let estimate = trip.fuelLiters else { continue }
            loggedKm += trip.distanceKm
            loggedLiters += estimate
            if loggedKm >= km { break }
        }
        guard loggedKm >= 30, loggedLiters > 0 else {
            fuelMessage = "В журнале пока мало поездок с расходом — нужно хотя бы 30 км."
            return
        }
        let estimated = loggedLiters / loggedKm * 100
        let real = liters / km * 100
        fuelFactor = min(max(real / estimated, 0.5), 2)
        fuelMessage = "Реально \(real.short) л/100 км, по оценке без поправки \(estimated.short). Поправка ×\(fuelFactor.formatted(.number.precision(.fractionLength(2))))."
        refuelKm = nil
        refuelLiters = nil
    }

    // MARK: - Голос

    @ViewBuilder
    private var voiceSection: some View {
        if AppVariant.newInterface { VoiceProvidersSection() }
        Section {
            Label(ClaudeAPI.isAvailable ? "Разбор команд: Claude" : "Разбор команд: простые правила (нет ключа Claude)",
                  systemImage: ClaudeAPI.isAvailable ? "sparkles" : "text.magnifyingglass")
            Text("Кнопка действия: Настройки → Кнопка действия → Команда быстрых команд → Pulse Drive «Голосовая команда». Или «Привет, Siri, слушай Pulse Drive». Siri только открывает приложение — фразу слушает Pulse Drive (речь распознаётся на телефоне), а понимает её Claude.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Примеры: «поехали домой», «ближайшая заправка Orlen», «Prądnicka 74», «запомни парковку», «где машина», «включи на ютубе подкаст», «закрой видео», «стоп навигация», «расскажи, что интересного рядом». Любой другой вопрос — Claude ответит вслух.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Text("Гид берёт места рядом из Википедии, рассказ составляет Claude. Стационарные камеры контроля скорости — из OpenStreetMap (© участники OpenStreetMap); мобильные радары и аварии — сообщения водителей в навигаторе Google.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Голосовые команды")
        }
    }

    // MARK: - Команды

    @ViewBuilder
    private var shortcutSection: some View {
        Section {
            Text("Запасной запуск через «Команды»")
                .font(.subheadline.weight(.semibold))
            Text("Команды → Автоматизация → Bluetooth → выберите магнитолу машины → «При подключении» → действие Pulse Drive «Начать поездку» → «Запускать сразу». Тогда телефон сам подтолкнёт журнал каждый раз, когда соединится с машиной.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Диагностика

    @ViewBuilder
    private var diagnosticsSection: some View {
        Section {
            if link.log.isEmpty {
                Text("Пока пусто").foregroundStyle(.secondary)
            } else {
                Button("Скопировать журнал") {
                    UIPasteboard.general.string = link.log.reversed().joined(separator: "\n")
                }
                ForEach(Array(link.log.prefix(30).enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                }
            }
        } header: {
            Text("Журнал связи")
        } footer: {
            Text("Шаги подключения к адаптеру, свежие сверху. Если связь не устанавливается, скопируйте журнал и пришлите его.")
        }
    }

    // MARK: - Пробуждение

    @ViewBuilder
    private var wakeSection: some View {
        Section {
            Button {
                service.identifyAdapter()
            } label: {
                HStack {
                    Text("Определить чип адаптера")
                    Spacer()
                    if service.isConfiguringWake { ProgressView() }
                }
            }
            .disabled(!link.isReady || service.isConfiguringWake)

            if let report = service.wakeReport {
                LabeledContent("Чип", value: chipTitle(report.chip))
                if let volts = report.voltage {
                    LabeledContent("Напряжение сейчас", value: "\(volts.formatted(.number.precision(.fractionLength(1)))) В")
                }
                Text(chipAdvice(report.chip))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if case .stn = report.chip {
                    Button("Настроить пробуждение при пуске двигателя") { service.configureWakeOnEngine() }
                        .disabled(!link.isReady || service.isConfiguringWake)
                }
                if case .elm2 = report.chip {
                    Toggle(isOn: Binding(
                        get: { service.adapterSleeps ?? true },
                        set: { service.setAdapterSleep(allowed: $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Адаптер может засыпать")
                            Text(service.adapterSleeps == false
                                 ? "Сон запрещён: адаптер всегда на связи, но понемногу (около 1 А·ч в сутки) тянет аккумулятор."
                                 : "Засыпает после стоянки и бережёт аккумулятор. Выключите, если не просыпается сам при пуске.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!link.isReady || service.isConfiguringWake)
                }
                ForEach(Array(report.lines.enumerated()), id: \.offset) { _, line in
                    Text(line).font(.caption2.monospaced()).textSelection(.enabled)
                }
            }
        } header: {
            Text("Сон и пробуждение адаптера")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
            Text("Делать при включённом зажигании. Пуск двигателя поднимает напряжение бортсети примерно с 12,5 до 13,5–14,4 В — по этому скачку адаптер может просыпаться сам, без кнопки.")
            }
        }
        Section {
            Toggle(isOn: Binding(
                get: { CarPrefs.flag(CarPrefs.warnNoAdapter) },
                set: {
                    UserDefaults.standard.set($0, forKey: CarPrefs.warnNoAdapter)
                    service.activate()
                })) {
                Text("Предупреждать, если адаптер не проснулся")
            }
        } footer: {
            Text("Если телефон видит, что машина едет быстрее 15 км/ч уже пару минут, а адаптер так и не подключился, придёт уведомление. Нужен доступ к геопозиции «Всегда».")
        }
    }

    private func chipTitle(_ chip: CarTripService.AdapterChip) -> String {
        switch chip {
        case .stn(let name): return name
        case .elm2(let name): return "ELM327 \(name)"
        case .clone(let name): return "\(name) (копия)"
        case .unknown: return "не определён"
        }
    }

    private func chipAdvice(_ chip: CarTripService.AdapterChip) -> String {
        switch chip {
        case .stn:
            return "Чип STN умеет засыпать после остановки двигателя и просыпаться при пуске. Нажмите кнопку ниже — приложение запишет настройки в адаптер и перезапустит его."
        case .elm2:
            return "Настоящий ELM327 v2: сон настраивается его параметрами, но автоматически приложение этого пока не делает. Скопируйте ответы ниже и пришлите — подберу команды."
        case .clone:
            return "Это копия ELM327: сном у неё управляет отдельный контроллер, командами его не перенастроить. Пробуждение при пуске даст только другой адаптер (например, Vgate vLinker MC+ или OBDLink CX). Пока поездки можно писать кнопкой «Начать запись по GPS» на экране приборов."
        case .unknown:
            return "Чип не распознан. Скопируйте ответы ниже и пришлите."
        }
    }

    // MARK: - Консоль

    @ViewBuilder
    private var consoleSection: some View {
        Section {
            HStack {
                TextField("Команда, например 010C", text: $consoleCommand)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
                    .onSubmit { sendConsole() }
                Button("Отправить") { sendConsole() }
                    .disabled(consoleCommand.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            ForEach(Array(consoleLog.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption.monospaced()).textSelection(.enabled)
            }
        } header: {
            Text("Консоль адаптера")
        } footer: {
            Text("Сырые команды ELM327 — для проверки, что отдаёт машина. 010C — обороты, 010D — скорость, ATRV — напряжение бортсети, ATDP — протокол шины.")
        }
    }

    private func sendConsole() {
        let command = consoleCommand.trimmingCharacters(in: .whitespaces).uppercased().replacingOccurrences(of: " ", with: "")
        guard !command.isEmpty else { return }
        consoleCommand = ""
        service.console(command) { answer in
            consoleLog.insert("> \(command)\n\(answer)", at: 0)
            if consoleLog.count > 12 { consoleLog.removeLast() }
        }
    }
}
