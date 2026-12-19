import SwiftUI
import MapKit

/// Просьба к навигатору открыть поиск по карте (голосом: «заедем на заправку Orlen»).
struct SearchRequest: Equatable {
    let id = UUID()
    var query: String
}

/// Найденное место — кандидат на заезд по пути.
struct RouteSearchResult: Identifiable, Equatable {
    let id = UUID()
    var name: String
    var address: String
    var lat: Double
    var lon: Double
    /// От машины по прямой, м.
    var fromCar: Double
    /// От линии маршрута по прямой, м; nil — маршрут неизвестен.
    var offRoute: Double?
    /// Крюк по дорогам: на сколько дольше и длиннее путь до конечного пункта с этим заездом.
    /// nil — ещё считается или посчитать не удалось.
    var detourSeconds: Double?
    var detourMeters: Double?
}

/// Поиск по карте во время навигации: несколько вариантов на выбор, как в Google Maps.
/// Выбранное место добавляется промежуточной точкой — конечный пункт остаётся прежним.
struct RouteSearchSheet: View {
    @State var query: String
    let near: CLLocationCoordinate2D?
    let routePath: [CLLocationCoordinate2D]
    /// Конечный пункт маршрута — крюк считается как «машина → место → конечный пункт» минус прямой путь.
    let destination: CLLocationCoordinate2D
    /// Найденные варианты — чтобы показать их метками на карте.
    let onResults: ([RouteSearchResult]) -> Void
    let onStop: (RouteSearchResult) -> Void
    let onDestination: (RouteSearchResult) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var results: [RouteSearchResult] = []
    @State private var searching = false
    @State private var searched = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            List {
                if searching {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Ищу…").foregroundStyle(.secondary)
                    }
                } else if results.isEmpty, searched {
                    Text("Ничего не нашлось. Попробуйте другое название.")
                        .foregroundStyle(.secondary)
                } else if results.isEmpty {
                    Text("Заправка, кафе, магазин, адрес — выбранное место станет заездом по пути, конечный пункт не изменится.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(results.enumerated()), id: \.element.id) { index, result in
                    row(index + 1, result)
                }
            }
            .listStyle(.plain)
            .navigationTitle("Поиск по карте")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: "Что найти по пути")
            .onSubmit(of: .search) { Task { await search() } }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") { dismiss() }
                }
            }
        }
        // Поиск запускается сам через полсекунды после остановки набора.
        .task(id: query) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }
            await search()
        }
        .onDisappear { onResults([]) }
    }

    private func row(_ number: Int, _ result: RouteSearchResult) -> some View {
        HStack(spacing: 12) {
            Text("\(number)")
                .font(.headline)
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.red, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(result.name).font(.headline).lineLimit(1)
                if !result.address.isEmpty {
                    Text(result.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Text(Self.describe(result))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
            }
            Spacer(minLength: 0)
            Button("Заехать") {
                onStop(result)
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            Menu {
                Button("Сделать конечным пунктом", systemImage: "flag.checkered") {
                    onDestination(result)
                    dismiss()
                }
            } label: {
                Image(systemName: "ellipsis.circle").font(.title3)
            }
        }
        .padding(.vertical, 2)
    }

    private static func describe(_ result: RouteSearchResult) -> String {
        func text(_ meters: Double) -> String {
            meters >= 1000 ? "\((meters / 1000).short) км" : "\(max(50, Int(meters / 50) * 50)) м"
        }
        // Крюк по дорогам — главное: 300 м по прямой от магистрали могут стоить 15 км через развязку.
        if let seconds = result.detourSeconds, let meters = result.detourMeters {
            let minutes = Int((seconds / 60).rounded())
            if minutes < 1, meters < 300 { return "По пути, без крюка" }
            return "Крюк +\(max(1, minutes)) мин · +\(text(max(0, meters)))"
        }
        return "\(text(result.fromCar)) по прямой · считаю крюк…"
    }

    @MainActor
    private func search() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text.count >= 2 else {
            results = []
            onResults([])
            return
        }
        searching = true
        defer { searching = false }
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = text
        if let near {
            request.region = MKCoordinateRegion(center: near, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
        }
        let items = (try? await MKLocalSearch(request: request).start().mapItems) ?? []
        guard !Task.isCancelled else { return }
        // Точки маршрута для оценки, далеко ли место от пути (не больше ~400 точек).
        let step = max(1, routePath.count / 400)
        let route = stride(from: 0, to: routePath.count, by: step).map { routePath[$0] }
        var found: [RouteSearchResult] = []
        for item in items.prefix(15) {
            let place: CLLocationCoordinate2D = item.placemark.coordinate
            let fromCar: Double = near.map { Self.meters($0, place) } ?? 0
            let off: Double? = route.isEmpty ? nil : route.map { Self.meters($0, place) }.min()
            let parts: [String?] = [item.placemark.thoroughfare, item.placemark.subThoroughfare, item.placemark.locality]
            let address: String = parts.compactMap { $0 }.joined(separator: " ")
            found.append(RouteSearchResult(name: item.name ?? text, address: address, lat: place.latitude,
                                           lon: place.longitude, fromCar: fromCar, offRoute: off))
        }
        // Сначала то, что ближе к маршруту и к машине.
        func rank(_ result: RouteSearchResult) -> Double { (result.offRoute ?? 0) + result.fromCar * 0.3 }
        found.sort { rank($0) < rank($1) }
        results = Array(found.prefix(8))
        searched = true
        onResults(results)
        await measureDetours(for: text)
    }

    /// Время и расстояние по дорогам между двумя точками (Apple Карты).
    private static func drive(_ from: CLLocationCoordinate2D, _ to: CLLocationCoordinate2D) async -> (seconds: Double, meters: Double)? {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: to))
        request.transportType = .automobile
        guard let eta = try? await MKDirections(request: request).calculateETA() else { return nil }
        return (eta.expectedTravelTime, eta.distance)
    }

    /// Крюк для каждого варианта: (машина → место → конечный пункт) минус (машина → конечный пункт), по дорогам.
    @MainActor
    private func measureDetours(for text: String) async {
        guard let near, !results.isEmpty else { return }
        let candidates = results
        let destination = destination
        guard let direct = await Self.drive(near, destination) else { return }
        let detours = await withTaskGroup(of: (UUID, Double, Double)?.self) { group in
            for candidate in candidates {
                group.addTask {
                    let place = CLLocationCoordinate2D(latitude: candidate.lat, longitude: candidate.lon)
                    async let first = Self.drive(near, place)
                    async let second = Self.drive(place, destination)
                    guard let a = await first, let b = await second else { return nil }
                    return (candidate.id, a.seconds + b.seconds - direct.seconds, a.meters + b.meters - direct.meters)
                }
            }
            var found: [UUID: (Double, Double)] = [:]
            for await item in group {
                if let item { found[item.0] = (item.1, item.2) }
            }
            return found
        }
        // Пока считали, запрос могли сменить.
        guard !Task.isCancelled, query.trimmingCharacters(in: .whitespaces) == text else { return }
        var updated = results
        for index in updated.indices {
            if let detour = detours[updated[index].id] {
                updated[index].detourSeconds = max(0, detour.0)
                updated[index].detourMeters = max(0, detour.1)
            }
        }
        // Сверху — с наименьшим крюком по времени; без оценки — в конце.
        updated.sort { ($0.detourSeconds ?? .infinity) < ($1.detourSeconds ?? .infinity) }
        results = updated
        onResults(results)
    }

    /// Расстояние по прямой, м (для коротких расстояний достаточно плоского приближения).
    private static func meters(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        let dLat = (a.latitude - b.latitude) * 111_320
        let dLon = (a.longitude - b.longitude) * 111_320 * cos(a.latitude * .pi / 180)
        return (dLat * dLat + dLon * dLon).squareRoot()
    }
}
