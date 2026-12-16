import SwiftUI
import CoreLocation
import GoogleMaps
import GoogleNavigation

/// Встроенный навигатор Google: ключ, дневной предел маршрутов.
enum GoogleNav {
    /// Ключ API из Info.plist (подставляется при сборке из секретов Codemagic).
    static var apiKey: String {
        let key = (Bundle.main.object(forInfoDictionaryKey: "GMSApiKey") as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return key.hasPrefix("$(") ? "" : key
    }

    static var isAvailable: Bool { !apiKey.isEmpty }

    /// Вызывается один раз при запуске приложения.
    static func configure() {
        guard isAvailable else { return }
        GMSServices.provideAPIKey(apiKey)
    }

    // Собственный предел: каждое построение маршрута платное сверх бесплатной тысячи в месяц.
    static let dailyLimit = 30
    private static let countKey = "nav.routesToday"
    private static let dayKey = "nav.routesDay"

    static var routesToday: Int {
        let defaults = UserDefaults.standard
        let today = Day.start().timeIntervalSince1970
        return defaults.double(forKey: dayKey) == today ? defaults.integer(forKey: countKey) : 0
    }

    static var canRoute: Bool { routesToday < dailyLimit }

    static func countRoute() {
        let defaults = UserDefaults.standard
        let today = Day.start().timeIntervalSince1970
        defaults.set(today, forKey: dayKey)
        defaults.set(routesToday + 1, forKey: countKey)
    }
}

/// Куда ехать.
struct NavTarget: Identifiable {
    let id = UUID()
    var name: String
    var lat: Double
    var lon: Double
}

/// Состояние навигации для SwiftUI-оверлея.
final class NavigationModel: NSObject, ObservableObject, GMSNavigatorListener {
    enum Phase: Equatable {
        case starting
        case guiding
        case arrived
        case failed(String)
    }

    @Published var phase: Phase = .starting
    @Published var remainingMeters: Double?
    @Published var remainingSeconds: TimeInterval?

    let target: NavTarget
    weak var mapView: GMSMapView?
    /// Запись поездки начата навигатором (адаптера не было) — закончим её при выходе.
    private var startedManualTrip = false
    private var routed = false

    init(target: NavTarget) {
        self.target = target
    }

    /// Карта создана: условия Google, затем маршрут.
    func attach(_ mapView: GMSMapView) {
        self.mapView = mapView
        GMSNavigationServices.showTermsAndConditionsDialogIfNeeded(withCompanyName: "Pulse Drive") { [weak self] accepted in
            guard let self else { return }
            guard accepted else {
                self.phase = .failed("Без согласия с условиями Google навигатор не работает")
                return
            }
            self.startRoute()
        }
    }

    private func startRoute() {
        guard let mapView, !routed else { return }
        guard GoogleNav.canRoute else {
            phase = .failed("Достигнут дневной предел: \(GoogleNav.dailyLimit) маршрутов")
            return
        }
        guard let waypoint = GMSNavigationWaypoint(
            location: CLLocationCoordinate2D(latitude: target.lat, longitude: target.lon), title: target.name) else {
            phase = .failed("Не удалось задать точку назначения")
            return
        }
        routed = true
        mapView.isNavigationEnabled = true
        mapView.travelMode = .driving
        mapView.settings.compassButton = true
        mapView.navigator?.add(self)
        GoogleNav.countRoute()
        mapView.navigator?.setDestinations([waypoint]) { [weak self] status in
            guard let self else { return }
            guard status == .OK else {
                self.phase = .failed(Self.describe(status))
                return
            }
            mapView.navigator?.isGuidanceActive = true
            mapView.navigator?.voiceGuidance = .alertsAndGuidance
            mapView.cameraMode = .following
            self.phase = .guiding
            self.updateRemaining()
            // Без адаптера поездка в журнал пишется по GPS.
            let service = CarTripService.shared
            if !service.isRecording {
                service.startManualTrip()
                self.startedManualTrip = true
            }
        }
    }

    private func updateRemaining() {
        guard let navigator = mapView?.navigator else { return }
        let meters = navigator.distanceToNextDestination
        let seconds = navigator.timeToNextDestination
        remainingMeters = meters >= 0 && meters < CLLocationDistanceMax ? meters : nil
        remainingSeconds = seconds >= 0 && seconds.isFinite ? seconds : nil
    }

    /// Выход из навигатора.
    func finish() {
        if let navigator = mapView?.navigator {
            navigator.isGuidanceActive = false
            navigator.clearDestinations()
            navigator.remove(self)
        }
        mapView?.isNavigationEnabled = false
        if startedManualTrip { CarTripService.shared.stopTrip() }
        startedManualTrip = false
    }

    private static func describe(_ status: GMSRouteStatus) -> String {
        switch status {
        case .noRouteFound: return "Маршрут не найден"
        case .networkError: return "Нет связи с сервером Google"
        case .quotaCheckFailed: return "Ключ Google не подходит или исчерпана квота"
        case .locationUnavailable: return "Нет геопозиции"
        default: return "Маршрут не построен (код \(status.rawValue))"
        }
    }

    // MARK: - GMSNavigatorListener

    func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        phase = .arrived
        navigator.isGuidanceActive = false
    }

    func navigator(_ navigator: GMSNavigator, didUpdateRemainingTime time: TimeInterval) {
        updateRemaining()
    }
}

/// Карта Google с навигацией внутри SwiftUI.
struct GoogleNavigationMap: UIViewRepresentable {
    let model: NavigationModel

    func makeUIView(context: Context) -> GMSMapView {
        let options = GMSMapViewOptions()
        options.camera = GMSCameraPosition(latitude: model.target.lat, longitude: model.target.lon, zoom: 14)
        let mapView = GMSMapView(options: options)
        DispatchQueue.main.async { model.attach(mapView) }
        return mapView
    }

    func updateUIView(_ uiView: GMSMapView, context: Context) {}
}

/// Экран навигатора: карта Google с ограничением скорости и спидометром, сверху — данные с адаптера.
struct CarNavigationView: View {
    @StateObject private var model: NavigationModel
    @ObservedObject private var service = CarTripService.shared
    @Environment(\.dismiss) private var dismiss

    init(target: NavTarget) {
        _model = StateObject(wrappedValue: NavigationModel(target: target))
    }

    private var per100: Double? {
        guard let rate = service.liveFuelRate, let speed = service.liveSpeed, speed >= 10 else { return nil }
        return rate / speed * 100
    }

    var body: some View {
        ZStack(alignment: .top) {
            GoogleNavigationMap(model: model)
                .ignoresSafeArea()
            VStack(spacing: 8) {
                topBar
                if case .failed(let message) = model.phase {
                    Text(message)
                        .font(.subheadline)
                        .padding(10)
                        .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
                if model.phase == .arrived {
                    Text("Вы приехали: \(model.target.name)")
                        .font(.headline)
                        .padding(10)
                        .background(.green.opacity(0.9), in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 12)
            // Оставляем место под подсказки поворотов Google сверху.
            .padding(.top, 110)
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear {
            model.finish()
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            if let meters = model.remainingMeters {
                chip(meters >= 1000 ? "\((meters / 1000).short) км" : "\(Int(meters)) м", "осталось")
            }
            if let seconds = model.remainingSeconds {
                chip(CarFormat.duration(seconds), "в пути")
            }
            if let rpm = service.liveRPM {
                chip("\(Int(rpm))", "об/мин")
            }
            if let per100 {
                chip(per100.short, "л/100")
            }
            Spacer()
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.title)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .accessibilityLabel("Закончить навигацию")
        }
    }

    private func chip(_ value: String, _ unit: String) -> some View {
        VStack(spacing: 0) {
            Text(value).font(.subheadline.weight(.bold).monospacedDigit())
            Text(unit).font(.caption2)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8))
    }
}
