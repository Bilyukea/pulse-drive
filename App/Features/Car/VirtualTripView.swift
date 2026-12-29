import SwiftUI
import SwiftData
import MapKit

/// Пропущенные поездки: следующая поездка началась не там, где закончилась предыдущая — машину перегоняли без записи.
final class MissedTripStore: ObservableObject {
    static let shared = MissedTripStore()
    private static let key = "trip.missedGaps"

    @Published private(set) var gaps: [VirtualTrip.Gap] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let saved = try? JSONDecoder().decode([VirtualTrip.Gap].self, from: data) {
            gaps = saved
        }
    }

    func add(_ gap: VirtualTrip.Gap) {
        DispatchQueue.main.async {
            guard !self.gaps.contains(where: { $0.before == gap.before }) else { return }
            self.gaps.append(gap)
            if self.gaps.count > 20 { self.gaps.removeFirst(self.gaps.count - 20) }
            self.save()
        }
    }

    func remove(_ gap: VirtualTrip.Gap) {
        gaps.removeAll { $0 == gap }
        save()
    }

    private func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(gaps), forKey: Self.key)
    }
}

/// Карточка «Машину перегоняли без записи» — на «Поездке» и в «Истории».
struct MissedTripCard: View {
    let gap: VirtualTrip.Gap
    @State private var adding = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Машину перегоняли без записи", systemImage: "questionmark.circle")
                .font(.headline)
            Text("Между \(gap.after.formatted(.dateTime.day().month().hour().minute())) и "
                 + "\(gap.before.formatted(.dateTime.hour().minute())): от «\(gap.fromName.isEmpty ? "места стоянки" : gap.fromName)» "
                 + "до «\(gap.toName.isEmpty ? "начала следующей поездки" : gap.toName)», "
                 + "\(CarFormat.km(gap.meters / 1000)) по прямой.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            HStack {
                Button("Добавить поездку") { adding = true }
                    .buttonStyle(.borderedProminent)
                Button("Не надо") { MissedTripStore.shared.remove(gap) }
                    .buttonStyle(.bordered)
            }
        }
        .sheet(isPresented: $adding) { VirtualTripView(gap: gap) }
    }
}

/// Добавить поездку без записи: откуда, куда, (заезд по пути), когда. Маршрут — по дорогам (карты Apple на телефоне),
/// расход — по среднему за последние поездки.
struct VirtualTripView: View {
    /// Точка маршрута.
    struct Stop: Equatable {
        var name: String
        var lat: Double
        var lon: Double
    }

    enum Slot: Identifiable {
        case from, via, to
        var id: Self { self }
    }

    var gap: VirtualTrip.Gap?

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @State private var from: Stop?
    @State private var via: Stop?
    @State private var to: Stop?
    @State private var start = Date().addingTimeInterval(-3600)
    @State private var knowsEnd = false
    @State private var end = Date()
    @State private var note = "за рулём не я"
    @State private var picking: Slot?
    @State private var route: (points: [(lat: Double, lon: Double)], meters: Double, seconds: TimeInterval)?
    @State private var routing = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Маршрут") {
                    stopRow("Откуда", stop: from, slot: .from)
                    stopRow("Заезд по пути", stop: via, slot: .via, optional: true)
                    stopRow("Куда", stop: to, slot: .to)
                }
                Section("Время") {
                    DatePicker("Начало", selection: $start, in: ...Date())
                    Toggle("Знаю, когда закончилась", isOn: $knowsEnd)
                    if knowsEnd {
                        DatePicker("Конец", selection: $end, in: start...Date())
                    }
                }
                Section("Примечание") {
                    TextField("Кто вёл, зачем ездили", text: $note)
                }
                Section {
                    if routing {
                        HStack { ProgressView(); Text("Строю маршрут…").foregroundStyle(.secondary) }
                    } else if let route {
                        let duration = VirtualTrip.duration(start: start, end: knowsEnd ? end : nil, expected: route.seconds)
                        LabeledContent("Расстояние", value: CarFormat.km(route.meters / 1000))
                        LabeledContent("В пути", value: CarFormat.duration(duration))
                        let liters = VirtualTrip.rawLiters(km: route.meters / 1000, recent: FuelStore.shared.recentTripFuel())
                        LabeledContent("Топливо, оценка", value: CarFormat.liters(liters * CarPrefs.fuelCorrection))
                        if let overlap = overlap(duration: duration) {
                            Text("Пересекается с записанной поездкой \(overlap.start.formatted(.dateTime.hour().minute())) – "
                                 + "\(overlap.end.formatted(.dateTime.hour().minute())). Проверьте время.")
                                .font(.footnote).foregroundStyle(.orange)
                        }
                    } else if let problem {
                        Text(problem).font(.footnote).foregroundStyle(.orange)
                    } else {
                        Text("Выберите «откуда» и «куда» — маршрут построится сам.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("Поездка будет помечена «без записи»: пробег, одометр и остаток топлива продолжатся без разрыва; "
                         + "в превышения скорости и поправку расхода она не входит.")
                }
            }
            .navigationTitle("Поездка без записи")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { save() }.disabled(route == nil || routing)
                }
            }
            .sheet(item: $picking) { slot in
                StopPicker(title: slot == .from ? "Откуда" : (slot == .to ? "Куда" : "Заезд по пути")) { stop in
                    switch slot {
                    case .from: from = stop
                    case .via: via = stop
                    case .to: to = stop
                    }
                }
            }
            .onAppear(perform: prefill)
            .onChange(of: from) { _, _ in buildRoute() }
            .onChange(of: via) { _, _ in buildRoute() }
            .onChange(of: to) { _, _ in buildRoute() }
        }
    }

    @ViewBuilder
    private func stopRow(_ title: String, stop: Stop?, slot: Slot, optional: Bool = false) -> some View {
        Button { picking = slot } label: {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Text(stop?.name ?? (optional ? "нет" : "выбрать"))
                    .foregroundStyle(stop == nil ? .secondary : .primary)
                    .lineLimit(1)
            }
        }
        .swipeActions {
            if optional, stop != nil { Button("Убрать", role: .destructive) { via = nil } }
        }
    }

    // MARK: Данные

    private func prefill() {
        if let gap {
            from = Stop(name: gap.fromName.isEmpty ? "Место стоянки" : gap.fromName, lat: gap.fromLat, lon: gap.fromLon)
            to = Stop(name: gap.toName.isEmpty ? "Начало следующей поездки" : gap.toName, lat: gap.toLat, lon: gap.toLon)
            start = gap.after.addingTimeInterval(5 * 60)
            end = gap.before.addingTimeInterval(-5 * 60)
            return
        }
        // По умолчанию «откуда» — где закончилась последняя поездка.
        var descriptor = FetchDescriptor<CarTrip>(sortBy: [SortDescriptor(\.end, order: .reverse)])
        descriptor.fetchLimit = 1
        if let last = try? context.fetch(descriptor).first, let point = last.track.last {
            from = Stop(name: last.endPlace.isEmpty ? "Конец последней поездки" : last.endPlace, lat: point.lat, lon: point.lon)
            start = max(start, last.end.addingTimeInterval(60))
        }
    }

    private func overlap(duration: TimeInterval) -> CarTrip? {
        let finish = start.addingTimeInterval(duration)
        let begin = start
        let descriptor = FetchDescriptor<CarTrip>(predicate: #Predicate { $0.start < finish && $0.end > begin })
        return try? context.fetch(descriptor).first
    }

    private func buildRoute() {
        guard let from, let to else {
            route = nil
            return
        }
        let stops = [from] + [via].compactMap { $0 } + [to]
        routing = true
        problem = nil
        Task {
            var points: [(lat: Double, lon: Double)] = []
            var meters = 0.0
            var seconds = 0.0
            for (a, b) in zip(stops, stops.dropFirst()) {
                guard let leg = await Self.leg(a, b) else {
                    route = nil
                    routing = false
                    problem = "Не удалось построить маршрут: \(a.name) → \(b.name). Нет связи или дороги не найдены."
                    return
                }
                points += points.isEmpty ? leg.points : Array(leg.points.dropFirst())
                meters += leg.meters
                seconds += leg.seconds
            }
            route = (points, meters, seconds)
            routing = false
        }
    }

    private static func leg(_ a: Stop, _ b: Stop) async -> (points: [(lat: Double, lon: Double)], meters: Double, seconds: TimeInterval)? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: a.lat, longitude: a.lon)))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: b.lat, longitude: b.lon)))
        request.transportType = .automobile
        guard let response = try? await MKDirections(request: request).calculate(), let best = response.routes.first else {
            return nil
        }
        let polyline = best.polyline
        var coordinates = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(), count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: polyline.pointCount))
        return (coordinates.map { (lat: $0.latitude, lon: $0.longitude) }, best.distance, best.expectedTravelTime)
    }

    private func save() {
        guard let route, let from, let to else { return }
        let duration = VirtualTrip.duration(start: start, end: knowsEnd ? end : nil, expected: route.seconds)
        let km = route.meters / 1000
        let trip = CarTrip(start: start, end: start.addingTimeInterval(duration))
        trip.isVirtual = true
        trip.distanceGpsKm = km
        trip.distanceManualKm = km
        trip.track = VirtualTrip.track(route: route.points, duration: duration)
        trip.maxSpeed = duration > 0 ? km / (duration / 3600) : 0
        trip.startPlace = from.name
        trip.endPlace = via.map { "\(to.name) (через \($0.name))" } ?? to.name
        trip.note = note.trimmingCharacters(in: .whitespaces)
        trip.fuelLiters = VirtualTrip.rawLiters(km: km, recent: FuelStore.shared.recentTripFuel())
        let price = UserDefaults.standard.double(forKey: CarPrefs.fuelPrice)
        trip.fuelPrice = price > 0 ? price : nil
        context.insert(trip)
        try? context.save()
        if let gap { MissedTripStore.shared.remove(gap) }
        FuelStore.shared.recompute()
        dismiss()
    }
}

/// Выбор точки: конец последней поездки, сохранённые места или поиск.
struct StopPicker: View {
    let title: String
    let picked: (VirtualTripView.Stop) -> Void

    @Environment(\.dismiss) private var dismiss
    @Query(sort: \SavedPlace.name) private var places: [SavedPlace]
    @State private var query = ""
    @State private var found: [MKMapItem] = []

    var body: some View {
        NavigationStack {
            List {
                if !found.isEmpty {
                    Section("Найдено") {
                        ForEach(found, id: \.self) { item in
                            Button {
                                let c = item.placemark.coordinate
                                choose(VirtualTripView.Stop(name: item.name ?? query, lat: c.latitude, lon: c.longitude))
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(item.name ?? "").foregroundStyle(.primary)
                                    Text(item.placemark.title ?? "").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if !places.isEmpty {
                    Section("Сохранённые места") {
                        ForEach(places) { place in
                            Button(place.name) {
                                choose(VirtualTripView.Stop(name: place.name, lat: place.lat, lon: place.lon))
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Адрес или название")
            .onSubmit(of: .search) { search() }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Отмена") { dismiss() } } }
        }
    }

    private func choose(_ stop: VirtualTripView.Stop) {
        picked(stop)
        dismiss()
    }

    private func search() {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let here = CarTripService.shared.liveCoordinate {
            request.region = MKCoordinateRegion(center: here, latitudinalMeters: 60_000, longitudinalMeters: 60_000)
        }
        Task {
            found = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
        }
    }
}
