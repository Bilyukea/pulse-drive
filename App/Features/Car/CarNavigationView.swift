import SwiftUI
import CoreLocation
import WebKit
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
    /// Насколько превышено ограничение, %; nil — не превышено.
    @Published var speedingPercent: Double?
    @Published private(set) var target: NavTarget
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

    /// Новый пункт назначения во время навигации (голосом).
    func reroute(to newTarget: NavTarget) {
        target = newTarget
        routed = false
        phase = .starting
        startRoute()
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
        mapView.navigator?.remove(self)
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

    func navigator(_ navigator: GMSNavigator, didUpdateSpeedingPercentage percentageAboveLimit: CGFloat) {
        speedingPercent = percentageAboveLimit > 0 ? Double(percentageAboveLimit) : nil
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

/// Окно YouTube (мобильный сайт) — только в режиме пассажира.
struct YouTubeWindow: UIViewRepresentable {
    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.allowsBackForwardNavigationGestures = true
        if let url = URL(string: "https://m.youtube.com") { view.load(URLRequest(url: url)) }
        return view
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// Экран навигатора: карта Google с ограничением скорости и спидометром, сверху — данные с адаптера.
/// Режим пассажира открывает окно YouTube; поверх видео всегда видны скорость и сигнал превышения,
/// а знак ограничения Google в левом нижнем углу карты окно не закрывает.
struct CarNavigationView: View {
    @StateObject private var model: NavigationModel
    @StateObject private var voice = VoiceSearch()
    @ObservedObject private var service = CarTripService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var passenger = false
    @State private var askPassenger = false
    @State private var showVideo = false
    @State private var voiceMessage: String?

    init(target: NavTarget) {
        _model = StateObject(wrappedValue: NavigationModel(target: target))
    }

    /// Скорость: адаптер, иначе GPS.
    private var speed: Double? { service.liveSpeed ?? service.liveGPSSpeed }

    private var per100: Double? {
        guard let rate = service.liveFuelRate, let speed = service.liveSpeed, speed >= 10 else { return nil }
        return rate / speed * 100
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                GoogleNavigationMap(model: model)
                    .ignoresSafeArea()
                VStack(spacing: 8) {
                    topBar
                    messages
                }
                .padding(.horizontal, 12)
                // Оставляем место под подсказки поворотов Google сверху.
                .padding(.top, 110)

                if showVideo && passenger {
                    videoPanel(width: geometry.size.width)
                }

                bottomButtons
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            service.startMonitoring()
        }
        .onDisappear {
            model.finish()
            voice.stop()
            service.stopMonitoring()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .confirmationDialog("Видео в машине", isPresented: $askPassenger, titleVisibility: .visible) {
            Button("Я пассажир, не за рулём") {
                passenger = true
                showVideo = true
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Смотреть видео за рулём опасно и запрещено. Включайте, только если телефон держит пассажир.")
        }
    }

    // MARK: - Верх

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

    @ViewBuilder
    private var messages: some View {
        if case .failed(let message) = model.phase {
            banner(message, color: .red)
        }
        if model.phase == .arrived {
            banner("Вы приехали: \(model.target.name)", color: .green)
        }
        if voice.isListening {
            banner(voice.transcript.isEmpty ? "Слушаю… скажите, куда ехать" : voice.transcript, color: .blue)
        }
        if let problem = voice.problem {
            banner(problem, color: .orange)
        }
        if let voiceMessage {
            banner(voiceMessage, color: .orange)
        }
    }

    private func banner(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.subheadline)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(color.opacity(0.88), in: RoundedRectangle(cornerRadius: 10))
            .foregroundStyle(.white)
    }

    // MARK: - Видео

    /// Окно видео справа сверху; левый нижний угол карты со знаком ограничения остаётся открытым.
    private func videoPanel(width: CGFloat) -> some View {
        VStack(spacing: 0) {
            speedStrip
            YouTubeWindow()
                .frame(height: min(width * 0.62, 300))
        }
        .frame(width: width - 24)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(radius: 6)
        .padding(.top, 180)
    }

    /// Плашка над видео: скорость и превышение — видна всегда, пока открыто видео.
    private var speedStrip: some View {
        let speeding = model.speedingPercent != nil
        return HStack(spacing: 10) {
            Image(systemName: speeding ? "exclamationmark.triangle.fill" : "speedometer")
            Text(speed.map { "\(Int($0.rounded())) км/ч" } ?? "— км/ч")
                .font(.headline.monospacedDigit())
            if let percent = model.speedingPercent {
                Text("превышение на \(Int(percent.rounded()))%")
                    .font(.subheadline.weight(.semibold))
            } else {
                Text("в пределах ограничения").font(.subheadline)
            }
            Spacer()
            Button {
                showVideo = false
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
            }
            .accessibilityLabel("Закрыть видео")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .foregroundStyle(.white)
        .background(speeding ? Color.red : Color.black.opacity(0.85))
    }

    // MARK: - Кнопки

    private var bottomButtons: some View {
        VStack {
            Spacer()
            HStack(spacing: 14) {
                Spacer()
                roundButton(voice.isListening ? "waveform" : "mic.fill",
                            tint: voice.isListening ? .red : .blue,
                            label: "Голосовой поиск") {
                    voice.isListening ? voice.stop() : listen()
                }
                roundButton("play.rectangle.fill", tint: showVideo ? .red : .gray, label: "YouTube") {
                    if showVideo {
                        showVideo = false
                    } else if passenger {
                        showVideo = true
                    } else {
                        askPassenger = true
                    }
                }
            }
            // Над нижней панелью Google (время прибытия), справа — чтобы не закрыть знак ограничения слева.
            .padding(.trailing, 16)
            .padding(.bottom, 120)
        }
    }

    private func roundButton(_ icon: String, tint: Color, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(tint, in: Circle())
                .shadow(radius: 4)
        }
        .accessibilityLabel(label)
    }

    private func listen() {
        voiceMessage = nil
        voice.start { phrase in
            Task { @MainActor in
                guard let found = await PlaceResolver.resolve(phrase, near: service.liveCoordinate) else {
                    voiceMessage = "Не нашла «\(phrase)»"
                    return
                }
                model.reroute(to: NavTarget(name: found.name, lat: found.lat, lon: found.lon))
            }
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
