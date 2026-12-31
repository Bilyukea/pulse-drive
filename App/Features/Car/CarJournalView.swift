import SwiftUI
import SwiftData
import UniformTypeIdentifiers

/// Форматы журнала пробегов.
enum CarFormat {
    /// «1 ч 05 мин» / «23 мин»
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int((seconds / 60).rounded())
        return minutes >= 60 ? "\(minutes / 60) ч \(String(format: "%02d", minutes % 60)) мин" : "\(minutes) мин"
    }

    static func km(_ value: Double) -> String { "\(value.short) км" }

    static func liters(_ value: Double) -> String { "≈\(value.short) л" }

    /// «184 532 км»
    static func odometer(_ value: Double) -> String {
        "\(Int(value.rounded()).formatted(.number.grouping(.automatic))) км"
    }
}

/// Журнал пробегов: что происходит сейчас, итоги за период и поездки по дням.
struct CarJournalView: View {
    @Environment(\.modelContext) private var context
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @Query(sort: \CarTrip.start, order: .reverse) private var trips: [CarTrip]
    @AppStorage(CarPrefs.enabled) private var enabled = false
    @AppStorage(CarPrefs.fuelFactor) private var fuelFactor = 1.0
    @State private var period = Period.week
    /// Свежая выгрузка CSV для «Поделиться»; собирается при каждом нажатии (B6).
    @State private var exportFile: ExportFile?
    @ObservedObject private var speedingStore = SpeedingStore.shared
    @ObservedObject private var missed = MissedTripStore.shared
    @State private var addingVirtual = false
    @State private var exportingPeriod = false
    @State private var importing = false

    enum Period: String, CaseIterable, Identifiable {
        case week = "Неделя"
        case month = "Месяц"
        case all = "Всё время"
        var id: String { rawValue }

        var since: Date {
            let calendar = Calendar.current
            switch self {
            case .week: return calendar.dateInterval(of: .weekOfYear, for: Date())?.start ?? .distantPast
            case .month: return calendar.dateInterval(of: .month, for: Date())?.start ?? .distantPast
            case .all: return .distantPast
            }
        }
    }

    private var correction: Double { fuelFactor > 0 ? fuelFactor : 1 }
    private var periodTrips: [CarTrip] { trips.filter { $0.start >= period.since } }

    /// Поездки по дням, свежие сверху.
    private var days: [(day: Date, trips: [CarTrip])] {
        Dictionary(grouping: periodTrips) { Day.start(of: $0.start) }
            .map { (day: $0.key, trips: $0.value.sorted { $0.start > $1.start }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        List {
            statusSection
            ForEach(missed.gaps, id: \.before) { gap in
                Section { MissedTripCard(gap: gap) }
            }
            totalsSection
            ForEach(days, id: \.day) { group in
                Section(group.day.formatted(.dateTime.weekday(.wide).day().month(.wide))) {
                    ForEach(group.trips) { trip in
                        NavigationLink {
                            CarTripDetailView(trip: trip)
                        } label: {
                            CarTripRow(trip: trip, correction: correction)
                        }
                        .swipeActions {
                            Button("Удалить", role: .destructive) { context.delete(trip) }
                        }
                        .contextMenu {
                            if let previous = previous(before: trip) {
                                Button {
                                    merge(previous, with: trip)
                                } label: {
                                    Label("Объединить с предыдущей", systemImage: "arrow.triangle.merge")
                                }
                            }
                        }
                    }
                }
            }
            if trips.isEmpty {
                Section {
                    Text(enabled
                         ? "Поездок пока нет. Заведите машину — запись начнётся сама."
                         : "Включите журнал и сопрягите адаптер OBD2 в настройках машины.")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle(AppVariant.newInterface ? "История" : "Журнал пробегов")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if AppVariant.newInterface {
                    // Настройки — на вкладке «Авто», без второго такого же экрана внутри истории.
                    Button {
                        AppRouter.shared.selectedTab = .auto
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Настройки — вкладка «Авто»")
                } else {
                    NavigationLink {
                        CarSettingsView()
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button { addingVirtual = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("Добавить поездку без записи")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        exportFile = CarExport.makeCSV(periodTrips, correction: correction).map(ExportFile.init)
                    } label: {
                        Label("Таблица CSV (поездка — строка)", systemImage: "tablecells")
                    }
                    .disabled(periodTrips.isEmpty)
                    Button {
                        exportFile = DetailedExport.make(periodTrips, correction: correction).map(ExportFile.init)
                    } label: {
                        Label("Подробно (JSON): треки и отсчёты", systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled(periodTrips.isEmpty)
                    Button { exportingPeriod = true } label: {
                        Label("За период: для разбора и Google Earth…", systemImage: "globe.europe.africa")
                    }
                    Divider()
                    Button { importing = true } label: {
                        Label("Импорт поездок с другого телефона…", systemImage: "square.and.arrow.down")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Выгрузить поездки")
            }
        }
        .sheet(item: $exportFile) { file in
            ShareSheet(items: [file.url])
        }
        .sheet(isPresented: $addingVirtual) { VirtualTripView() }
        .sheet(isPresented: $exportingPeriod) { PeriodExportView() }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result { AppRouter.shared.importSummary = TripImporter.run(url) }
        }
        .onAppear { service.wake() }
    }

    // MARK: - Сейчас

    @ViewBuilder
    private var statusSection: some View {
        Section {
            // В новом интерфейсе приборы — на вкладке «Поездка», места — на вкладке «Карта».
            if !AppVariant.newInterface {
                NavigationLink {
                    CarMonitorView()
                } label: {
                    Label("Приборы и живая карта", systemImage: "gauge.with.dots.needle.67percent")
                }
                NavigationLink {
                    CarPlacesView()
                } label: {
                    Label("Места, поиск и парковка", systemImage: "mappin.and.ellipse")
                }
            }
            HStack {
                Image(systemName: service.isRecording ? "record.circle.fill" : "car")
                    .foregroundStyle(service.isRecording ? Color.red : Color.secondary)
                Text(link.bluetoothProblem ?? service.status).font(.subheadline)
            }
            // Поездки, которые ещё не записаны в журнал (B1, B2), — видно сразу, а не «тихо».
            if let problem = service.saveProblem {
                Label(problem, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            } else if service.pendingTrips > 0 {
                Label("Ждут записи в журнал: \(service.pendingTrips)", systemImage: "tray.full")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if service.isRecording {
                HStack(alignment: .firstTextBaseline) {
                    liveValue(service.liveDistanceKm.formatted(.number.precision(.fractionLength(1))), "км")
                    Spacer()
                    liveValue(service.liveSpeed.map { String(Int($0)) } ?? "—", "км/ч")
                    Spacer()
                    if let start = service.liveStart {
                        TimelineView(.periodic(from: .now, by: 1)) { timeline in
                            liveValue(formatClock(timeline.date.timeIntervalSince(start)), "мин")
                        }
                    }
                }
                if let liters = service.liveFuelLiters {
                    LabeledContent("Топливо за поездку", value: CarFormat.liters(liters))
                }
            }
        }
    }

    private func liveValue(_ value: String, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(value).font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
    }

    // MARK: - Итоги

    @ViewBuilder
    private var totalsSection: some View {
        Section {
            Picker("Период", selection: $period) {
                ForEach(Period.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            let list = periodTrips
            let km = list.reduce(0) { $0 + $1.distanceKm }
            let time = list.reduce(0) { $0 + $1.duration }
            LabeledContent("Пробег", value: CarFormat.km(km))
            LabeledContent("За рулём", value: CarFormat.duration(time))
            LabeledContent("Поездок", value: "\(list.count)")
            // Расход считаем только по поездкам, где он измерен, — иначе литры на 100 км занижаются.
            let fuelled = list.filter { $0.fuelLiters != nil }
            let liters = fuelled.reduce(0) { $0 + ($1.fuel(factor: correction) ?? 0) }
            let fuelledKm = fuelled.reduce(0) { $0 + $1.distanceKm }
            if liters > 0 {
                LabeledContent("Топливо, оценка", value: CarFormat.liters(liters))
                if fuelledKm >= 1 {
                    LabeledContent("Средний расход, оценка", value: "≈\((liters / fuelledKm * 100).short) л/100 км")
                }
            }
            // Превышения за период — по поездкам, для которых ограничения уже посчитаны.
            if AppVariant.newInterface, let speeding = speedingStore.total(uids: list.map(\.uid)), speeding.knownKm >= 1 {
                LabeledContent("С превышением") {
                    Text("\(SpeedingText.percent(speeding.overShare)) пути · \(CarFormat.duration(speeding.overSeconds))")
                        .foregroundStyle(SpeedingText.color(speeding.overShare))
                }
                LabeledContent("Больше чем на 20 км/ч", value: CarFormat.km(speeding.over20Km))
            }
            if let odometer = currentOdometer {
                LabeledContent(odometer.fromCar ? "Одометр (с машины)" : "Одометр (расчётный)",
                               value: CarFormat.odometer(odometer.km))
            }
        } header: {
            Text("Итоги")
        }
    }

    /// Последнее показание одометра: с машины, если она его отдаёт, иначе расчётное от ручного ввода.
    private var currentOdometer: (km: Double, fromCar: Bool)? {
        if let fromCar = trips.lazy.compactMap({ $0.odoEndKm ?? $0.odoStartKm }).first {
            return (fromCar, true)
        }
        return CarOdometer.current(trips: trips).map { ($0, false) }
    }

    // MARK: - Объединение

    /// Поездка, которая была прямо перед этой.
    private func previous(before trip: CarTrip) -> CarTrip? {
        trips.first { $0.start < trip.start }
    }

    /// Склеивает две поездки в одну (например, остановку на заправке посреди дороги).
    private func merge(_ first: CarTrip, with second: CarTrip) {
        // Склейка в PulseCore: участки пробега ставятся друг за другом (B3).
        first.fill(from: first.record.merged(with: second.record))
        context.delete(second)
        try? context.save()
    }
}

/// Строка поездки в журнале.
struct CarTripRow: View {
    let trip: CarTrip
    let correction: Double

    private var route: String {
        switch (trip.startPlace.isEmpty, trip.endPlace.isEmpty) {
        case (false, false): return "\(trip.startPlace) → \(trip.endPlace)"
        case (false, true): return trip.startPlace
        case (true, false): return "→ \(trip.endPlace)"
        default: return ""
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text("\(trip.start.formatted(date: .omitted, time: .shortened)) – \(trip.end.formatted(date: .omitted, time: .shortened))")
                    .font(.subheadline.monospacedDigit())
                Spacer()
                Text(CarFormat.km(trip.distanceKm)).font(.headline.monospacedDigit())
            }
            if !route.isEmpty {
                Text(route).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
            if trip.isVirtual {
                Label("Без записи · оценка" + (trip.note.isEmpty ? "" : " · \(trip.note)"),
                      systemImage: "point.topleft.down.to.point.bottomright.filled.curvepath")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            HStack(spacing: 10) {
                Text(CarFormat.duration(trip.duration))
                if let per100 = trip.fuelPer100(factor: correction) {
                    Text("≈\(per100.short) л/100")
                }
                if AppVariant.newInterface {
                    if let cost = TripQuality.cost(fuelLiters: trip.fuelLiters, factor: correction, priceAtTrip: trip.fuelPrice,
                                                   currentPrice: UserDefaults.standard.double(forKey: CarPrefs.fuelPrice)) {
                        Text("≈\(cost.value.short) zł\(cost.byCurrentPrice ? "*" : "")")
                    }
                    if let coverage = TripQuality.coverage(trip.segments), coverage.gps > 0.02 {
                        Text("GPS \(Int((coverage.gps * 100).rounded()))%")
                    }
                }
                if trip.distanceMismatch {
                    Label("адаптер и GPS расходятся", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            if !trip.note.isEmpty {
                Text(trip.note).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
    }
}

/// Выгрузка журнала пробегов в CSV (содержимое и имя файла — PulseCore, `TripCSV`).
enum CarExport {
    static func makeCSV(_ trips: [CarTrip], correction: Double, now: Date = Date()) -> URL? {
        let rows = trips.map { trip in
            TripCSV.Row(start: trip.start, end: trip.end, from: trip.startPlace, to: trip.endPlace,
                        km: trip.distanceKm, kmObd: trip.distanceObdKm, kmGps: trip.distanceGpsKm,
                        durationMinutes: trip.duration / 60, avgKmh: trip.avgSpeed, maxKmh: trip.maxSpeed,
                        fuelLiters: trip.fuel(factor: correction), litersPer100: trip.fuelPer100(factor: correction),
                        odoStartKm: trip.odoStartKm, odoEndKm: trip.odoEndKm, note: trip.note)
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PulseDrive", isDirectory: true)
        // Прошлые выгрузки больше не нужны: в «Поделиться» уходит только свежая.
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(TripCSV.fileName(at: now))
        return (try? TripCSV.data(rows).write(to: url, options: .atomic)) != nil ? url : nil
    }
}

/// Файл для «Поделиться».
struct ExportFile: Identifiable {
    let url: URL
    var id: URL { url }
}

/// Системное окно «Поделиться» для файла, собранного прямо перед показом.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
