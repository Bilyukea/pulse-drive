import SwiftUI
import SwiftData
import MapKit

/// Цвета нового интерфейса Lab (этап C): тёмный графит и коралловый акцент Pulse.
enum PulseStyle {
    static let coral = Color(red: 1.0, green: 0.42, blue: 0.36)
    static let graphite = Color(red: 0.11, green: 0.12, blue: 0.13)
    static let card = Color(red: 0.17, green: 0.18, blue: 0.20)
    /// Минимальная область нажатия.
    static let tap: CGFloat = 44
}

/// Главная вкладка «Поездка» (C1): стоянка, движение, навигация, завершение.
/// Запись, навигация и адаптер — независимы: потеря адаптера не закрывает карту, конец маршрута не останавливает журнал.
struct TripHomeView: View {
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var voice = VoiceCommander.shared
    @Query(sort: \ParkingSpot.date, order: .reverse) private var parkings: [ParkingSpot]
    @Query(sort: \CarTrip.start, order: .reverse) private var trips: [CarTrip]
    @AppStorage(CarPrefs.enabled) private var autoRecord = false
    @AppStorage(CarPrefs.carName) private var carName = CarPrefs.defaultCarName
    @AppStorage("trip.summaryDismissed") private var dismissedSummary = ""
    @ObservedObject private var missed = MissedTripStore.shared
    @AppStorage(DashboardControl.profileKey) private var gaugeProfileRaw = GaugeProfile.city.rawValue
    @AppStorage(DashboardControl.customKey) private var gaugeCustomRaw = DashboardControl.defaultCustom
    @AppStorage(CarPrefs.fuelPrice) private var fuelPrice = 0.0
    @AppStorage(CarPrefs.tankLiters) private var tankLiters = 0.0
    @State private var showGauges = false
    @State private var gaugeRefresh = 0
    /// Карточка аккумулятора — только если включена в разделе «Аккумулятор».
    @AppStorage(BatteryPrefs.onHomeKey) private var batteryOnHome = false
    @State private var confirmStop = false
    @State private var openedTrip: CarTrip?
    @State private var position: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    @Environment(\.modelContext) private var context

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { timeline in
            let now = timeline.date
            let snapshot = service.snapshot
            let speed = SpeedReading.resolve(snapshot, now: now)
            let screen = LabScreenshot.forcedScreen ?? TripScreen.resolve(
                navigationActive: router.navTarget != nil,
                recording: service.isRecording,
                moving: (speed?.kmh ?? 0) > 3,
                summaryPending: service.lastSummary?.isPending(now: now, dismissedID: dismissedSummary) ?? false)
            ScrollView {
                VStack(spacing: 14) {
                    modePicker
                    statusLine(snapshot: snapshot, now: now)
                    switch screen {
                    case .parked: parked
                    case .driving: driving(speed: speed, now: now)
                    case .navigation:
                        navigation(speed: speed)
                        driving(speed: speed, now: now)
                    case .summary: summary
                    }
                }
                .padding(16)
            }
            .background(PulseStyle.graphite.ignoresSafeArea())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("trip.\(screen.rawValue)")
        }
        .navigationTitle("Поездка")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(PulseStyle.graphite, for: .navigationBar)
        .environment(\.colorScheme, .dark)
        .onAppear {
            service.startMonitoring()
            service.wake()
            FuelStore.shared.recompute()
            #if LAB
            if let state = LabScreenshot.state {
                LabScreenshot.seed(into: context)
                service.applyScreenshot(state)
                if state.screen == .navigation { router.navStatus = "15:34 · 9 мин · 3,5 км" }
            }
            #endif
        }
        .onDisappear { service.stopMonitoring() }
        .confirmationDialog("Закончить поездку?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Закончить и сохранить") { service.stopTrip() }
        }
        .navigationDestination(item: $openedTrip) { CarTripDetailView(trip: $0) }
    }

    // MARK: - Трек и навигация — один раздел

    /// «Трек / Навигация»: переключение в любой момент. Маршрут при этом не сбрасывается — навигатор просто
    /// сворачивается или разворачивается; без маршрута «Навигация» ведёт к выбору места.
    private var modePicker: some View {
        Picker("Режим", selection: Binding(
            get: { 0 },
            set: { value in
                guard value == 1 else { return }
                if router.navTarget != nil {
                    router.navMinimized = false
                } else {
                    router.selectedTab = .go
                }
            })) {
            Label("Трек", systemImage: "point.topleft.down.to.point.bottomright.curvepath").tag(0)
            Label("Навигация", systemImage: "location.north.line.fill").tag(1)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("trip.mode")
    }

    // MARK: - Статус данных

    private func statusLine(snapshot: LiveSnapshot, now: Date) -> some View {
        let status = DataStatus.resolve(snapshot: snapshot, recording: service.isRecording, now: now)
        return HStack(spacing: 8) {
            Label(status.title, systemImage: status.icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(status == .noData ? Color.secondary : (service.isRecording ? PulseStyle.coral : .primary))
            Spacer(minLength: 4)
            if let last = snapshot.lastMeasurement {
                Text("данные \(Self.age(now.timeIntervalSince(last))) назад")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - Стоянка

    @ViewBuilder
    private var parked: some View {
        card {
            VStack(alignment: .leading, spacing: 6) {
                Text(carName).font(.title2.weight(.bold))
                Label(link.isReady ? "Адаптер на связи" : (link.bluetoothProblem ?? "Адаптер не на связи"),
                      systemImage: link.isReady ? "checkmark.circle" : "antenna.radiowaves.left.and.right.slash")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Label(autoRecord ? "Автозапись поездок включена" : "Автозапись выключена — включите во вкладке «Авто»",
                      systemImage: autoRecord ? "record.circle" : "pause.circle")
                    .font(.subheadline)
                    .foregroundStyle(autoRecord ? Color.secondary : Color.orange)
            }
        }
        ForEach(missed.gaps, id: \.before) { gap in
            card { MissedTripCard(gap: gap) }
        }
        NavigationLink { FuelView() } label: {
            card { FuelHomeCard() }
        }
        .buttonStyle(.plain)
        if batteryOnHome {
            NavigationLink { BatteryView() } label: {
                card { BatteryHomeCard() }
            }
            .buttonStyle(.plain)
        }
        if let spot = parkings.first {
            NavigationLink { ParkingDetailView(spot: spot) } label: {
                card {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Label("Парковка", systemImage: "parkingsign.circle").font(.headline)
                            Text(spot.address.isEmpty ? "Точка на карте" : spot.address).font(.subheadline)
                            Text(CarPlacesView.parkingDetails(spot)).font(.caption).foregroundStyle(.secondary)
                            Text(spot.date, format: .dateTime.day().month().hour().minute())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        if let trip = trips.first {
            Button { openedTrip = trip } label: {
                card {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Последняя поездка").font(.headline)
                            Text("\(CarFormat.km(trip.distanceKm)) · \(CarFormat.duration(trip.duration))")
                                .font(.subheadline.monospacedDigit())
                            Text(trip.start, format: .dateTime.day().month().hour().minute())
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        VStack(spacing: 10) {
            primaryButton("Куда едем", icon: "magnifyingglass") { router.selectedTab = .go }
            HStack(spacing: 10) {
                secondaryButton("К машине", icon: "car.fill") { goToCar() }
                    .disabled(parkings.isEmpty)
                secondaryButton("Запись GPS", icon: "location.circle") { service.startManualTrip() }
            }
        }
    }

    // MARK: - Движение без маршрута

    @ViewBuilder
    private func driving(speed: SpeedReading?, now: Date) -> some View {
        card {
            VStack(spacing: 2) {
                Text(speed.map { "\(Int($0.kmh.rounded()))" } ?? "—")
                    .font(.system(size: 84, weight: .bold, design: .rounded).monospacedDigit())
                    .contentTransition(.numericText())
                    .accessibilityLabel(speed.map { "Скорость \(Int($0.kmh.rounded())) километров в час" } ?? "Скорость неизвестна")
                Text(speed.map { "км/ч · \($0.source.rawValue)" } ?? "нет данных о скорости")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
        }
        HStack(spacing: 10) {
            metric(service.liveStart.map { CarFormat.duration(now.timeIntervalSince($0)) } ?? "—", "в пути")
            metric(CarFormat.km(service.liveDistanceKm), "пройдено")
            metric(averageConsumption.map { "≈\($0.short)" } ?? "—", "л/100 · расчёт")
        }
        gaugeTiles(now: now)
        TripMapView(segments: TrackSegment.build(service.liveTrack),
                    start: service.liveTrack.first.map(TrackSegment.coordinate),
                    showsUser: true, position: $position)
            .frame(height: 260)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        HStack(spacing: 10) {
            secondaryButton(voice.isListening ? "Слушаю…" : "Голос", icon: voice.isListening ? "waveform" : "mic.fill") {
                voice.toggle()
            }
            if router.navTarget == nil {
                secondaryButton("Маршрут", icon: "arrow.triangle.turn.up.right.diamond") { router.selectedTab = .go }
            }
        }
        if service.isRecording {
            Button(role: .destructive) { confirmStop = true } label: {
                Label(service.isManual ? "Остановить запись" : "Закончить поездку", systemImage: "stop.circle")
                    .frame(maxWidth: .infinity, minHeight: PulseStyle.tap)
            }
            .buttonStyle(.bordered)
        }
    }

    /// Приборы выбранного профиля (те же, что в навигаторе) плитками. В отличие от плашки навигатора, здесь
    /// выбранный прибор виден всегда: нет данных с адаптера — «—», чтобы было понятно, что он выбран, но не читается.
    @ViewBuilder
    private func gaugeTiles(now: Date) -> some View {
        let _ = gaugeRefresh
        let profile = GaugeProfile(rawValue: gaugeProfileRaw) ?? .city
        let gauges = DashboardControl.gauges(profile)
        let values = GaugeValues(service: service, now: now, price: fuelPrice, tank: tankLiters)
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Приборы · \(profile.title)").font(.subheadline.weight(.semibold))
                Spacer()
                Button("Изменить") { showGauges = true }.font(.subheadline)
            }
            if gauges.isEmpty {
                Text("В профиле «\(profile.title)» приборов нет.").font(.footnote).foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3), spacing: 10) {
                    ForEach(gauges, id: \.self) { gauge in
                        metric(values.text(gauge) ?? "—", gauge.title)
                            .foregroundStyle(values.warning(gauge) ? Color.red : Color.primary)
                    }
                }
            }
        }
        .sheet(isPresented: $showGauges, onDismiss: { gaugeRefresh += 1 }) {
            GaugeProfilePicker().presentationDetents([.medium, .large])
        }
    }

    /// Средний расход за поездку: только если расход измерялся и пройдено хотя бы 300 м.
    private var averageConsumption: Double? {
        guard let liters = service.liveFuelLiters, service.liveDistanceKm >= 0.3 else { return nil }
        return liters / service.liveDistanceKm * 100
    }

    // MARK: - Навигация (навигатор свёрнут)

    @ViewBuilder
    private func navigation(speed: SpeedReading?) -> some View {
        card {
            VStack(alignment: .leading, spacing: 6) {
                Label(router.navTarget?.name ?? (LabScreenshot.isActive ? "Пример: Рынок" : "Маршрут"), systemImage: "arrow.triangle.turn.up.right.circle.fill")
                    .font(.title3.weight(.bold))
                if !router.navStatus.isEmpty {
                    Text(router.navStatus).font(.headline.monospacedDigit())
                }
                Text(service.isRecording ? "Поездка записывается" : "Запись поездки не идёт — навигация работает сама по себе")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        primaryButton("Открыть навигатор", icon: "map") { router.navMinimized = false }
    }

    // MARK: - Завершение

    @ViewBuilder
    private var summary: some View {
        if let summary = service.lastSummary {
            card {
                VStack(alignment: .leading, spacing: 10) {
                    saveStatus(summary.save)
                    HStack(spacing: 10) {
                        metric(CarFormat.km(summary.km), "пробег")
                        metric(CarFormat.duration(summary.duration), "в пути")
                    }
                    HStack(spacing: 10) {
                        metric(summary.fuelLiters.map { "≈\($0.short) л" } ?? "—",
                               summary.fuelPartial ? "топливо · не весь путь" : "топливо · расчёт")
                        metric(summary.cost.map { "≈\($0.short) zł" } ?? "—", summary.cost == nil ? "нет цены топлива" : "стоимость")
                    }
                    if summary.parking != nil {
                        Label("Парковка записана в конце поездки", systemImage: "parkingsign.circle")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 10) {
                secondaryButton("Открыть поездку", icon: "doc.text.magnifyingglass") {
                    openedTrip = trips.first { $0.uid == summary.id }
                }
                .disabled(!trips.contains { $0.uid == summary.id })
                secondaryButton("Закрыть", icon: "xmark") { dismissedSummary = summary.id }
            }
        }
    }

    private func saveStatus(_ state: TripSummary.SaveState) -> some View {
        let (text, icon, color): (String, String, Color) = {
            switch state {
            case .saving: return ("Сохраняю поездку…", "hourglass", .secondary)
            case .saved: return ("Поездка сохранена", "checkmark.circle.fill", .green)
            case .waiting(let why): return ("Не сохранена: \(why)", "exclamationmark.triangle.fill", .orange)
            case .tooShort: return ("Слишком короткая — в журнал не записана", "info.circle", .secondary)
            }
        }()
        return Label(text, systemImage: icon).font(.headline).foregroundStyle(color)
    }

    // MARK: - Детали

    private func goToCar() {
        guard let spot = parkings.first else { return }
        router.navigate(name: "Машина", lat: spot.lat, lon: spot.lon)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PulseStyle.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func metric(_ value: String, _ caption: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(caption).font(.caption2).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 56)
        .padding(.vertical, 6)
        .background(PulseStyle.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private func primaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.headline)
                .frame(maxWidth: .infinity, minHeight: 50)
        }
        .buttonStyle(.borderedProminent)
        .tint(PulseStyle.coral)
    }

    private func secondaryButton(_ title: String, icon: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .frame(maxWidth: .infinity, minHeight: PulseStyle.tap)
        }
        .buttonStyle(.bordered)
        .tint(PulseStyle.coral)
    }

    /// «4 с», «2 мин», «3 ч»
    static func age(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(max(0, Int(seconds))) с" }
        if seconds < 3600 { return "\(Int(seconds / 60)) мин" }
        return "\(Int(seconds / 3600)) ч"
    }
}
