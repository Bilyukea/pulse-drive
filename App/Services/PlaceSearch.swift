import Foundation
import MapKit
import UIKit

/// Живой поиск мест: подсказки по мере ввода (MapKit), с приоритетом вокруг текущего положения.
final class PlaceSearch: NSObject, ObservableObject, MKLocalSearchCompleterDelegate {
    @Published var query = "" {
        didSet { update() }
    }
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var error: String?

    private let completer = MKLocalSearchCompleter()

    override init() {
        super.init()
        completer.delegate = self
        completer.resultTypes = [.address, .pointOfInterest]
    }

    /// Искать в первую очередь вокруг этой точки.
    func focus(on coordinate: CLLocationCoordinate2D?) {
        guard let coordinate else { return }
        completer.region = MKCoordinateRegion(center: coordinate, latitudinalMeters: 50_000, longitudinalMeters: 50_000)
    }

    private func update() {
        let text = query.trimmingCharacters(in: .whitespaces)
        if text.isEmpty {
            suggestions = []
            completer.cancel()
        } else {
            completer.queryFragment = text
        }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        suggestions = Array(completer.results.prefix(15))
        error = nil
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        self.error = "Поиск недоступен: \(error.localizedDescription)"
    }

    /// Найти точку по выбранной подсказке.
    func resolve(_ completion: MKLocalSearchCompletion) async -> MKMapItem? {
        let request = MKLocalSearch.Request(completion: completion)
        if completer.region.span.latitudeDelta > 0 { request.region = completer.region }
        return try? await MKLocalSearch(request: request).start().mapItems.first
    }
}

/// Маршрут во внешнем навигаторе: Google Maps, если установлен, иначе Apple Maps.
enum RouteLauncher {
    static var hasGoogleMaps: Bool {
        guard let url = URL(string: "comgooglemaps://") else { return false }
        return UIApplication.shared.canOpenURL(url)
    }

    /// Проложить маршрут до точки. `walking` — пешком (к парковке).
    static func open(lat: Double, lon: Double, name: String, walking: Bool = false) {
        let mode = walking ? "walking" : "driving"
        if hasGoogleMaps,
           let url = URL(string: "comgooglemaps://?daddr=\(lat),\(lon)&directionsmode=\(mode)&nav=1") {
            UIApplication.shared.open(url)
            return
        }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: CLLocationCoordinate2D(latitude: lat, longitude: lon)))
        item.name = name
        item.openInMaps(launchOptions: [
            MKLaunchOptionsDirectionsModeKey: walking ? MKLaunchOptionsDirectionsModeWalking : MKLaunchOptionsDirectionsModeDriving,
        ])
    }

    /// Адрес одной строкой из результата поиска.
    static func address(of item: MKMapItem) -> String {
        let mark = item.placemark
        let street = [mark.thoroughfare, mark.subThoroughfare].compactMap { $0 }.joined(separator: " ")
        return [street, mark.locality ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")
    }

    /// Расстояние, «350 м» / «4,2 км».
    static func distance(from: CLLocationCoordinate2D?, lat: Double, lon: Double) -> String? {
        guard let from else { return nil }
        let km = OBDMath.haversineKm(lat1: from.latitude, lon1: from.longitude, lat2: lat, lon2: lon)
        return km < 1 ? "\(Int((km * 1000 / 10).rounded()) * 10) м" : "\(km.short) км"
    }
}
