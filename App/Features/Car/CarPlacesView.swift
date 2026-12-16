import SwiftUI
import SwiftData
import MapKit

/// Места: где машина, сохранённые места, живой поиск и маршрут в навигаторе.
struct CarPlacesView: View {
    @Environment(\.modelContext) private var context
    @ObservedObject private var service = CarTripService.shared
    @StateObject private var search = PlaceSearch()
    @Query(sort: \ParkingSpot.date, order: .reverse) private var parkings: [ParkingSpot]
    @Query(sort: \SavedPlace.created, order: .reverse) private var places: [SavedPlace]

    @State private var position: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var found: FoundPlace?
    @State private var editing: SavedPlace?
    @State private var resolving = false
    @StateObject private var voice = VoiceSearch()

    /// Найденное место, ещё не сохранённое.
    struct FoundPlace: Identifiable {
        let id = UUID()
        var name: String
        var address: String
        var lat: Double
        var lon: Double
    }

    private var parking: ParkingSpot? { parkings.first }

    /// Частые сверху: по последнему маршруту, потом по дате сохранения.
    private var sortedPlaces: [SavedPlace] {
        places.sorted { ($0.lastUsed ?? $0.created) > ($1.lastUsed ?? $1.created) }
    }

    private var isSearching: Bool { !search.query.trimmingCharacters(in: .whitespaces).isEmpty }

    var body: some View {
        List {
            if isSearching {
                searchResults
            } else {
                mapSection
                parkingSection
                placesSection
            }
        }
        .navigationTitle("Места")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if voice.isListening {
                        voice.stop()
                    } else {
                        // Фраза голосом попадает в поиск — дальше подсказки как при вводе.
                        voice.start { phrase in
                            search.query = phrase
                            // Названия улиц по-польски: Claude сверяет русскую и польскую расшифровки.
                            let polish = voice.polishTranscript
                            Task { @MainActor in
                                if let better = await CommandParser.placeQuery(
                                    phrase, polish: polish, near: CarTripService.shared.liveCoordinate) {
                                    search.query = better
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: voice.isListening ? "waveform" : "mic.fill")
                        .foregroundStyle(voice.isListening ? Color.red : Color.accentColor)
                }
                .accessibilityLabel("Голосовой поиск")
            }
        }
        .searchable(text: $search.query, placement: .navigationBarDrawer(displayMode: .always),
                    prompt: "Адрес или место")
        .autocorrectionDisabled()
        .onAppear {
            service.startMonitoring()
            search.focus(on: service.liveCoordinate)
        }
        .onDisappear { service.stopMonitoring() }
        .onChange(of: service.liveCoordinate?.latitude) { _, _ in search.focus(on: service.liveCoordinate) }
        .sheet(item: $found) { place in
            FoundPlaceSheet(place: place, navigate: { navigate(name: place.name, lat: place.lat, lon: place.lon) }) { name, category in
                let saved = SavedPlace(name: name, address: place.address, lat: place.lat, lon: place.lon, category: category)
                context.insert(saved)
                try? context.save()
            }
            .presentationDetents([.medium, .large])
        }
        .sheet(item: $editing) { place in
            EditPlaceSheet(place: place)
                .presentationDetents([.medium])
        }
    }

    // MARK: - Поиск

    @ViewBuilder
    private var searchResults: some View {
        Section {
            if resolving { ProgressView() }
            if let error = search.error {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
            ForEach(Array(search.suggestions.enumerated()), id: \.offset) { _, suggestion in
                Button {
                    Task { await pick(suggestion) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(suggestion.title).foregroundStyle(.primary)
                        if !suggestion.subtitle.isEmpty {
                            Text(suggestion.subtitle).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            // Сохранённые места тоже ищутся по названию и адресу.
            let text = search.query.lowercased()
            ForEach(places.filter { $0.name.lowercased().contains(text) || $0.address.lowercased().contains(text) }) { place in
                placeRow(place)
            }
        }
    }

    @MainActor
    private func pick(_ suggestion: MKLocalSearchCompletion) async {
        resolving = true
        defer { resolving = false }
        guard let item = await search.resolve(suggestion) else { return }
        let coordinate = item.placemark.coordinate
        found = FoundPlace(name: item.name ?? suggestion.title,
                           address: RouteLauncher.address(of: item),
                           lat: coordinate.latitude, lon: coordinate.longitude)
    }

    // MARK: - Карта

    private var mapSection: some View {
        Section {
            Map(position: $position) {
                UserAnnotation()
                if let parking {
                    Annotation("Машина", coordinate: CLLocationCoordinate2D(latitude: parking.lat, longitude: parking.lon)) {
                        Image(systemName: "car.circle.fill")
                            .font(.title)
                            .foregroundStyle(.white, .blue)
                    }
                }
                ForEach(places) { place in
                    Marker(place.name, systemImage: place.icon,
                           coordinate: CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon))
                        .tint(.orange)
                }
            }
            .mapControls {
                MapUserLocationButton()
                MapCompass()
            }
            .frame(height: 260)
            .listRowInsets(EdgeInsets())
        }
    }

    // MARK: - Парковка

    @ViewBuilder
    private var parkingSection: some View {
        Section {
            if let parking {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Label(parking.address.isEmpty ? "Место парковки" : parking.address, systemImage: "parkingsign.circle.fill")
                            .font(.headline)
                        Spacer()
                        if let distance = RouteLauncher.distance(from: service.liveCoordinate, lat: parking.lat, lon: parking.lon) {
                            Text(distance).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                    Text("\(parking.automatic ? "Записано в конце поездки" : "Записано вручную"), \(parking.date.formatted(.relative(presentation: .named)))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                TextField("Заметка: этаж, сектор, до скольки оплачено", text: Bindable(parking).note)
                Button {
                    RouteLauncher.open(lat: parking.lat, lon: parking.lon, name: "Машина", walking: true)
                } label: {
                    Label("Пешком к машине", systemImage: "figure.walk")
                }
            } else {
                Text("Место парковки запишется само в конце поездки. Или нажмите кнопку ниже, когда припаркуетесь.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button {
                service.saveParkingHere()
            } label: {
                Label("Я припарковался здесь", systemImage: "mappin.and.ellipse")
            }
            .disabled(service.liveCoordinate == nil)
        } header: {
            Text("Где машина")
        }
    }

    // MARK: - Сохранённые

    @ViewBuilder
    private var placesSection: some View {
        Section {
            if places.isEmpty {
                Text("Найдите место через поиск вверху и сохраните его — оно появится здесь и на карте.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(sortedPlaces) { place in
                placeRow(place)
                    .swipeActions {
                        Button("Удалить", role: .destructive) { context.delete(place) }
                        Button("Изменить") { editing = place }.tint(.gray)
                    }
            }
        } header: {
            Text("Мои места")
        } footer: {
            Text(GoogleNav.isAvailable
                 ? "Маршрут открывается во встроенном навигаторе Google: ограничение скорости на участке, ваша скорость, голосовые подсказки. Поездка пишется в журнал. Предел — \(GoogleNav.dailyLimit) маршрутов в день, сегодня построено \(GoogleNav.routesToday)."
                 : (RouteLauncher.hasGoogleMaps
                    ? "Маршрут откроется в Google Maps. Поездка при этом пишется в журнал в фоне."
                    : "Google Maps не установлен — маршрут откроется в Картах Apple."))
        }
    }

    /// Маршрут: встроенный навигатор Google, если ключ есть, иначе внешнее приложение.
    private func navigate(name: String, lat: Double, lon: Double) {
        if GoogleNav.isAvailable {
            found = nil
            // Даём закрыться карточке места, затем открываем навигатор.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                AppRouter.shared.navigate(name: name, lat: lat, lon: lon)
            }
        } else {
            RouteLauncher.open(lat: lat, lon: lon, name: name)
        }
    }

    private func placeRow(_ place: SavedPlace) -> some View {
        Button {
            place.lastUsed = Date()
            navigate(name: place.name, lat: place.lat, lon: place.lon)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: place.icon)
                    .frame(width: 28, height: 28)
                    .foregroundStyle(.white)
                    .background(Color.orange, in: Circle())
                VStack(alignment: .leading, spacing: 2) {
                    Text(place.name).foregroundStyle(.primary)
                    if !place.address.isEmpty {
                        Text(place.address).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                if let distance = RouteLauncher.distance(from: service.liveCoordinate, lat: place.lat, lon: place.lon) {
                    Text(distance).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.blue)
            }
        }
    }
}

/// Карточка найденного места: маршрут или сохранить.
private struct FoundPlaceSheet: View {
    let place: CarPlacesView.FoundPlace
    let navigate: () -> Void
    let save: (String, String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var category = "star"
    @State private var saved = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Map(initialPosition: .region(MKCoordinateRegion(
                        center: CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon),
                        latitudinalMeters: 600, longitudinalMeters: 600))) {
                        Marker(place.name, coordinate: CLLocationCoordinate2D(latitude: place.lat, longitude: place.lon))
                    }
                    .frame(height: 180)
                    .listRowInsets(EdgeInsets())
                    if !place.address.isEmpty { Text(place.address).font(.subheadline) }
                    Button {
                        navigate()
                    } label: {
                        Label("Маршрут", systemImage: "arrow.triangle.turn.up.right.circle.fill")
                    }
                    if GoogleNav.isAvailable {
                        Button {
                            RouteLauncher.open(lat: place.lat, lon: place.lon, name: place.name)
                        } label: {
                            Label("Открыть в Google Maps", systemImage: "arrow.up.forward.app")
                        }
                    }
                }
                Section("Сохранить в мои места") {
                    TextField("Название", text: $name)
                    Picker("Категория", selection: $category) {
                        ForEach(SavedPlace.categories) { item in
                            Label(item.title, systemImage: item.icon).tag(item.id)
                        }
                    }
                    Button(saved ? "Сохранено" : "Сохранить") {
                        save(name.isEmpty ? place.name : name, category)
                        saved = true
                    }
                    .disabled(saved)
                }
            }
            .navigationTitle(place.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
            .onAppear { name = place.name }
        }
    }
}

/// Правка сохранённого места.
private struct EditPlaceSheet: View {
    @Bindable var place: SavedPlace
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Название", text: $place.name)
                Picker("Категория", selection: $place.category) {
                    ForEach(SavedPlace.categories) { item in
                        Label(item.title, systemImage: item.icon).tag(item.id)
                    }
                }
                TextField("Заметка", text: $place.note, axis: .vertical)
                if !place.address.isEmpty {
                    LabeledContent("Адрес", value: place.address)
                }
            }
            .navigationTitle("Место")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Готово") { dismiss() } }
            }
        }
    }
}
