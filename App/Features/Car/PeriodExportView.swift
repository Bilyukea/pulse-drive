import SwiftUI
import SwiftData

/// «История» → выгрузка → «За период…»: всё для разбора с Claude (JSON и сводная таблица точек) и трек для Google Earth.
struct PeriodExportView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CarPrefs.fuelFactor) private var fuelFactor = 1.0

    @State private var from = Calendar.current.date(byAdding: .day, value: -30, to: Date()) ?? Date()
    @State private var to = Date()
    @State private var json = true
    @State private var points = true
    @State private var kml = true
    @State private var raw = false
    @State private var share: ShareItems?
    @State private var problem: String?

    struct ShareItems: Identifiable {
        let id = UUID()
        let urls: [URL]
    }

    private var correction: Double { fuelFactor > 0 ? fuelFactor : 1 }

    private var trips: [CarTrip] {
        let start = Calendar.current.startOfDay(for: from)
        let end = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: to)) ?? to
        let descriptor = FetchDescriptor<CarTrip>(predicate: #Predicate { $0.start >= start && $0.start < end },
                                                  sortBy: [SortDescriptor(\.start)])
        return (try? context.fetch(descriptor)) ?? []
    }

    private var rawURL: URL? {
        guard let url = CarTripService.shared.rawRecorder?.url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("С", selection: $from, in: ...to, displayedComponents: .date)
                    DatePicker("По", selection: $to, in: from...Date(), displayedComponents: .date)
                    let list = trips
                    LabeledContent("Поездок", value: "\(list.count)")
                    LabeledContent("Пробег", value: CarFormat.km(list.reduce(0) { $0 + $1.distanceKm }))
                } header: {
                    Text("Период")
                }
                Section {
                    Toggle(isOn: $json) {
                        VStack(alignment: .leading) {
                            Text("Для разбора (JSON)")
                            Text("Поездки целиком: треки, посекундные отсчёты, участки, превышения, аккумулятор, заправки")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $points) {
                        VStack(alignment: .leading) {
                            Text("Сводный трек (CSV)")
                            Text("Все точки подряд: время, координаты, скорость, обороты, расход, высота")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Toggle(isOn: $kml) {
                        VStack(alignment: .leading) {
                            Text("Google Earth (KML)")
                            Text("Поездки линиями по дням; прорежено до \(TrackExport.maxVertices.formatted()) точек — "
                                 + "в пределах лимитов Google Earth и «Моих карт»")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if AppVariant.isLab, rawURL != nil {
                        Toggle(isOn: $raw) {
                            VStack(alignment: .leading) {
                                Text("Сырые данные адаптера (Lab)")
                                Text("Файл записи сырых данных — как есть, за всё время записи")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Файлы")
                } footer: {
                    Text("Файлы с реальными координатами уходят только туда, куда вы их отправите. Чтобы разобрать с Claude — "
                         + "«Поделиться» → Claude или «Сохранить в Файлы» и прикрепить в чат. Google Earth: на компьютере "
                         + "earth.google.com → «Новый проект» → «Импортировать файл».")
                }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(.orange)
                }
            }
            .navigationTitle("Выгрузка за период")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Выгрузить") { export() }
                        .disabled(!(json || points || kml || raw))
                }
            }
            .sheet(item: $share) { items in ShareSheet(items: items.urls) }
        }
    }

    private func export() {
        let list = trips
        guard !list.isEmpty || raw else {
            problem = "За этот период поездок нет."
            return
        }
        problem = nil
        let stamp = "\(from.formatted(.iso8601.year().month().day()))_\(to.formatted(.iso8601.year().month().day()))"
        let folder = FileManager.default.temporaryDirectory
        var urls: [URL] = []
        if json, let url = DetailedExport.make(list, correction: correction) {
            let named = folder.appendingPathComponent("pulse-drive-\(stamp).json")
            try? FileManager.default.removeItem(at: named)
            if (try? FileManager.default.moveItem(at: url, to: named)) != nil { urls.append(named) } else { urls.append(url) }
        }
        let exportTrips = list.map { trip in
            TrackExport.Trip(uid: trip.uid, start: trip.start, end: trip.end, startPlace: trip.startPlace,
                             endPlace: trip.endPlace, km: trip.distanceKm, liters: trip.fuel(factor: correction),
                             virtual: trip.isVirtual, track: trip.track, samples: trip.samples)
        }
        if points {
            let url = folder.appendingPathComponent("pulse-drive-trek-\(stamp).csv")
            if (try? Data(TrackExport.pointsCSV(exportTrips).utf8).write(to: url, options: .atomic)) != nil { urls.append(url) }
        }
        if kml {
            let title = "Pulse Drive · \(from.formatted(date: .abbreviated, time: .omitted)) – \(to.formatted(date: .abbreviated, time: .omitted))"
            let url = folder.appendingPathComponent("pulse-drive-\(stamp).kml")
            if (try? Data(TrackExport.kml(exportTrips, title: title).utf8).write(to: url, options: .atomic)) != nil { urls.append(url) }
        }
        if raw, let rawURL { urls.append(rawURL) }
        guard !urls.isEmpty else {
            problem = "Не удалось подготовить файлы."
            return
        }
        share = ShareItems(urls: urls)
    }
}
