import SwiftUI
import SwiftData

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
    @State private var exportURL: URL?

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
        .navigationTitle("Журнал пробегов")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    CarSettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                if let exportURL {
                    ShareLink(item: exportURL) { Image(systemName: "square.and.arrow.up") }
                } else {
                    Button {
                        exportURL = CarExport.makeCSV(periodTrips, correction: correction)
                    } label: {
                        Image(systemName: "tablecells")
                    }
                    .disabled(periodTrips.isEmpty)
                }
            }
        }
        .onChange(of: period) { _, _ in exportURL = nil }
        .onAppear { service.wake() }
    }

    // MARK: - Сейчас

    @ViewBuilder
    private var statusSection: some View {
        Section {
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
            HStack {
                Image(systemName: service.isRecording ? "record.circle.fill" : "car")
                    .foregroundStyle(service.isRecording ? Color.red : Color.secondary)
                Text(link.bluetoothProblem ?? service.status).font(.subheadline)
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
        let manual = first.distanceManualKm != nil || second.distanceManualKm != nil
        let totalKm = first.distanceKm + second.distanceKm
        let shift = second.start.timeIntervalSince(first.start)
        first.track = CarTripService.thin(
            first.track + second.track.map { TripPoint(t: $0.t + shift, lat: $0.lat, lon: $0.lon, kmh: $0.kmh) }, limit: 3000)
        first.speeds = CarTripService.thin(
            first.speeds + second.speeds.map { TripSpeedSample(t: $0.t + shift, kmh: $0.kmh) }, limit: 1200)
        first.samples = CarTripService.thin(
            first.samples + second.samples.map {
                TripSample(t: $0.t + shift, kmh: $0.kmh, rpm: $0.rpm, lph: $0.lph, alt: $0.alt)
            }, limit: 3600)
        first.gpsOnly = first.gpsOnly && second.gpsOnly
        first.distanceObdKm += second.distanceObdKm
        first.distanceGpsKm += second.distanceGpsKm
        if first.fuelLiters != nil || second.fuelLiters != nil {
            first.fuelLiters = (first.fuelLiters ?? 0) + (second.fuelLiters ?? 0)
        }
        first.maxSpeed = max(first.maxSpeed, second.maxSpeed)
        first.odoEndKm = second.odoEndKm
        first.coolantC = second.coolantC ?? first.coolantC
        first.fuelLevelEnd = second.fuelLevelEnd ?? first.fuelLevelEnd
        first.endPlace = second.endPlace
        first.end = second.end
        if !second.note.isEmpty {
            first.note = first.note.isEmpty ? second.note : first.note + "; " + second.note
        }
        if manual { first.distanceManualKm = totalKm }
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
            HStack(spacing: 10) {
                Text(CarFormat.duration(trip.duration))
                if let per100 = trip.fuelPer100(factor: correction) {
                    Text("≈\(per100.short) л/100")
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

/// Выгрузка журнала пробегов в CSV.
enum CarExport {
    static func makeCSV(_ trips: [CarTrip], correction: Double) -> URL? {
        let iso = ISO8601DateFormatter()
        iso.timeZone = .current
        func field(_ text: String) -> String { "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        func number(_ value: Double?, _ digits: Int = 2) -> String {
            guard let value else { return "" }
            return String(format: "%.\(digits)f", value)
        }
        let header = "start,end,from,to,km,km_obd,km_gps,duration_min,avg_kmh,max_kmh,fuel_l,l_per_100km,odo_start_km,odo_end_km,note"
        let rows = trips.sorted { $0.start < $1.start }.map { trip in
            [iso.string(from: trip.start), iso.string(from: trip.end), field(trip.startPlace), field(trip.endPlace),
             number(trip.distanceKm), number(trip.distanceObdKm), number(trip.distanceGpsKm),
             number(trip.duration / 60, 0), number(trip.avgSpeed, 1), number(trip.maxSpeed, 0),
             number(trip.fuel(factor: correction)), number(trip.fuelPer100(factor: correction), 1),
             number(trip.odoStartKm, 0), number(trip.odoEndKm, 0), field(trip.note)].joined(separator: ",")
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PulseDrive", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("trips.csv")
        let text = ([header] + rows).joined(separator: "\n")
        return (try? text.write(to: url, atomically: true, encoding: .utf8)) != nil ? url : nil
    }
}
