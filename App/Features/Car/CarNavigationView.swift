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

/// Ближайший манёвр — для собственной шапки навигатора.
struct NavStep: Equatable {
    var icon: String
    var meters: Double?
    var road: String
    var instruction: String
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
    /// Ближайший манёвр и следующий за ним.
    @Published var step: NavStep?
    @Published var nextStep: NavStep?
    @Published var isRerouting = false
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
        step = nil
        nextStep = nil
        startRoute()
    }

    /// Отступы карты: элементы Google (знак ограничения, спидометр, кнопка «к себе») не уходят под наши панели.
    func setPadding(top: CGFloat, bottom: CGFloat) {
        mapView?.padding = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    /// Вернуть камеру к машине.
    func recenter() {
        mapView?.cameraMode = .following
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
        // Шапку и подвал рисуем сами (в стиле iOS); от Google остаются карта, знак ограничения и спидометр.
        mapView.settings.isNavigationHeaderEnabled = false
        mapView.settings.isNavigationFooterEnabled = false
        mapView.settings.isNavigationReportIncidentButtonEnabled = false
        mapView.settings.isRecenterButtonEnabled = false
        mapView.settings.compassButton = false
        mapView.shouldDisplaySpeedLimit = true
        mapView.shouldDisplaySpeedometer = true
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

    /// Значок манёвра из набора iOS (SF Symbols).
    private static func icon(for maneuver: GMSNavigationManeuver) -> String {
        switch maneuver {
        case .turnLeft, .onRampLeft, .offRampLeft, .turnSharpLeft, .onRampSharpLeft, .offRampSharpLeft:
            return "arrow.turn.up.left"
        case .turnRight, .onRampRight, .offRampRight, .turnSharpRight, .onRampSharpRight, .offRampSharpRight:
            return "arrow.turn.up.right"
        case .turnSlightLeft, .turnKeepLeft, .forkLeft, .onRampSlightLeft, .onRampKeepLeft,
             .offRampSlightLeft, .offRampKeepLeft:
            return "arrow.up.left"
        case .turnSlightRight, .turnKeepRight, .forkRight, .onRampSlightRight, .onRampKeepRight,
             .offRampSlightRight, .offRampKeepRight:
            return "arrow.up.right"
        case .turnUTurnClockwise, .onRampUTurnClockwise, .offRampUTurnClockwise:
            return "arrow.uturn.right"
        case .turnUTurnCounterClockwise, .onRampUTurnCounterClockwise, .offRampUTurnCounterClockwise:
            return "arrow.uturn.left"
        case .mergeLeft, .mergeRight, .mergeUnspecified:
            return "arrow.triangle.merge"
        case .destination, .destinationLeft, .destinationRight:
            return "flag.checkered"
        case .ferryBoat, .ferryTrain:
            return "ferry.fill"
        case .straight, .depart, .nameChange, .onRampUnspecified, .offRampUnspecified, .unknown:
            return "arrow.up"
        default:
            // Остались только круговые развязки.
            return "arrow.triangle.2.circlepath"
        }
    }

    private static func describe(_ info: GMSNavigationStepInfo, meters: Double?) -> NavStep {
        var road = info.simpleRoadName.isEmpty ? info.fullRoadName : info.simpleRoadName
        if let exit = info.exitNumber, !exit.isEmpty { road = "Съезд \(exit)" + (road.isEmpty ? "" : " · \(road)") }
        let roundabout = icon(for: info.maneuver) == "arrow.triangle.2.circlepath"
        if roundabout, info.roundaboutTurnNumber > 0 {
            road = "\(info.roundaboutTurnNumber)-й съезд" + (road.isEmpty ? "" : " · \(road)")
        }
        return NavStep(icon: icon(for: info.maneuver), meters: meters, road: road, instruction: info.fullInstructionText)
    }

    // MARK: - GMSNavigatorListener

    func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        phase = .arrived
        step = nil
        nextStep = nil
        navigator.isGuidanceActive = false
    }

    func navigator(_ navigator: GMSNavigator, didUpdateRemainingTime time: TimeInterval) {
        updateRemaining()
    }

    func navigator(_ navigator: GMSNavigator, didUpdateSpeedingPercentage percentageAboveLimit: CGFloat) {
        speedingPercent = percentageAboveLimit > 0 ? Double(percentageAboveLimit) : nil
    }

    /// Пошаговые данные маршрута — из них рисуется наша шапка.
    @objc(navigator:didUpdateNavInfo:)
    func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
        isRerouting = navInfo.navState == .rerouting
        guard navInfo.navState == .enroute, let current = navInfo.currentStep else {
            if navInfo.navState != .rerouting { step = nil; nextStep = nil }
            return
        }
        let meters = navInfo.distanceToCurrentStepMeters
        step = Self.describe(current, meters: meters >= 0 && meters.isFinite ? meters : nil)
        nextStep = navInfo.remainingSteps.first.map { Self.describe($0, meters: $0.distanceFromPrevStepMeters) }
        let total = navInfo.distanceToFinalDestinationMeters
        let seconds = navInfo.timeToFinalDestinationSeconds
        if total >= 0, total.isFinite { remainingMeters = total }
        if seconds >= 0, seconds.isFinite { remainingSeconds = seconds }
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

/// Окно YouTube (мобильный сайт). Одно на всё приложение: вход в аккаунт и место в ролике не теряются,
/// когда окно закрывают и открывают снова.
final class YouTubeBrowser: ObservableObject {
    static let shared = YouTubeBrowser()

    let webView: WKWebView
    private var loaded = false

    private init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Данные сайта (вход в аккаунт Google) хранятся на телефоне постоянно.
        configuration.websiteDataStore = .default()
        // Представляемся мобильным Safari: без этого Google не пускает ко входу в аккаунт.
        configuration.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .black
    }

    /// Открыть главную или результаты поиска.
    func open(query: String?) {
        var address = "https://m.youtube.com"
        if let query, !query.isEmpty,
           let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            address += "/results?search_query=\(encoded)"
        } else if loaded {
            return
        }
        loaded = true
        if let url = URL(string: address) { webView.load(URLRequest(url: url)) }
    }

    func home() {
        loaded = true
        if let url = URL(string: "https://m.youtube.com") { webView.load(URLRequest(url: url)) }
    }

    func signIn() {
        loaded = true
        let address = "https://accounts.google.com/ServiceLogin?service=youtube&continue=https%3A%2F%2Fm.youtube.com%2F"
        if let url = URL(string: address) { webView.load(URLRequest(url: url)) }
    }

    /// Окно закрыто — звук не должен продолжаться.
    func pause() {
        webView.evaluateJavaScript("document.querySelectorAll('video').forEach(function (v) { v.pause(); });")
    }
}

struct YouTubeWindow: UIViewRepresentable {
    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .black
        attach(to: container)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if YouTubeBrowser.shared.webView.superview !== uiView { attach(to: uiView) }
    }

    private func attach(to container: UIView) {
        let webView = YouTubeBrowser.shared.webView
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(webView)
    }
}

/// Экран навигатора: карта Google, поверх неё свои панели в стиле iOS — манёвр сверху, время прибытия и кнопки снизу.
/// Окно YouTube перетаскивается за верхнюю плашку и меняет размер за нижний правый угол;
/// на плашке всегда видны скорость и превышение.
struct CarNavigationView: View {
    @StateObject private var model: NavigationModel
    @ObservedObject private var voice = VoiceCommander.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var service = CarTripService.shared
    @Environment(\.dismiss) private var dismiss
    @State private var showVideo = false
    @State private var videoFull = false
    /// Положение (левый верхний угол) и размер окна видео — запоминаются между поездками.
    @AppStorage("video.x") private var videoX = 12.0
    @AppStorage("video.y") private var videoY = 150.0
    @AppStorage("video.w") private var videoW = 0.0
    @AppStorage("video.h") private var videoH = 240.0
    @State private var dragStart: CGPoint?
    @State private var sizeStart: CGSize?

    private let stripHeight: CGFloat = 40
    private let barHeight: CGFloat = 86
    private let headerHeight: CGFloat = 96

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
            ZStack(alignment: .topLeading) {
                GoogleNavigationMap(model: model)
                    .ignoresSafeArea()

                VStack(spacing: 8) {
                    header
                    carChips
                    messages
                    Spacer()
                    sideButtons
                    bottomBar
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 4)

                if showVideo {
                    videoPanel(in: geometry.size)
                }
            }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            service.startMonitoring()
            // Карта создаётся чуть позже экрана.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                model.setPadding(top: headerHeight + 8, bottom: barHeight + 8)
            }
        }
        .onDisappear {
            model.finish()
            voice.stop()
            YouTubeBrowser.shared.pause()
            service.stopMonitoring()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        // Голосом: «поехали в …» во время навигации — перестроить маршрут, не закрывая навигатор.
        .onChange(of: router.rerouteTarget?.id) { _, _ in
            guard let target = router.rerouteTarget else { return }
            router.rerouteTarget = nil
            model.reroute(to: target)
        }
        // Голосом: «включи на ютубе …» / «закрой видео».
        .onChange(of: router.videoRequest?.id) { _, _ in
            guard let request = router.videoRequest else { return }
            router.videoRequest = nil
            if request.close {
                closeVideo()
            } else {
                YouTubeBrowser.shared.open(query: request.query)
                showVideo = true
            }
        }
    }

    // MARK: - Шапка: ближайший манёвр

    private var header: some View {
        HStack(spacing: 14) {
            Image(systemName: headerIcon)
                .font(.system(size: 38, weight: .bold))
                .frame(width: 52)
            VStack(alignment: .leading, spacing: 2) {
                Text(headerTitle)
                    .font(.system(size: 30, weight: .bold, design: .rounded).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
                Text(headerSubtitle)
                    .font(.headline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.75)
                    .opacity(0.92)
            }
            Spacer(minLength: 0)
            if let next = model.nextStep, model.step != nil {
                VStack(spacing: 2) {
                    Text("затем").font(.caption2).opacity(0.8)
                    Image(systemName: next.icon).font(.title3.weight(.semibold))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: headerHeight, alignment: .leading)
        .background(headerColor.gradient, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
    }

    private var headerColor: Color {
        switch model.phase {
        case .failed: return .red
        case .arrived: return .green
        default: return Color(red: 0.0, green: 0.42, blue: 0.95)
        }
    }

    private var headerIcon: String {
        switch model.phase {
        case .failed: return "exclamationmark.triangle.fill"
        case .arrived: return "flag.checkered"
        case .starting: return "point.topleft.down.to.point.bottomright.curvepath"
        case .guiding: return model.isRerouting ? "arrow.triangle.2.circlepath" : (model.step?.icon ?? "arrow.up")
        }
    }

    private var headerTitle: String {
        switch model.phase {
        case .failed: return "Маршрута нет"
        case .arrived: return "Вы приехали"
        case .starting: return "Строю маршрут…"
        case .guiding:
            if model.isRerouting { return "Перестраиваю…" }
            if let meters = model.step?.meters { return Self.distance(meters) }
            return model.remainingMeters.map(Self.distance) ?? "В пути"
        }
    }

    private var headerSubtitle: String {
        switch model.phase {
        case .failed(let message): return message
        case .arrived, .starting: return model.target.name
        case .guiding:
            guard let step = model.step else { return model.target.name }
            return step.road.isEmpty ? (step.instruction.isEmpty ? model.target.name : step.instruction) : step.road
        }
    }

    /// 1840 → «1,8 км», 320 → «300 м», 45 → «50 м»
    private static func distance(_ meters: Double) -> String {
        if meters >= 10_000 { return "\(Int((meters / 1000).rounded())) км" }
        if meters >= 1000 { return "\((meters / 1000).short) км" }
        let step: Double = meters >= 300 ? 50 : 10
        return "\(Int(max(step, (meters / step).rounded() * step))) м"
    }

    // MARK: - Данные адаптера и сообщения

    @ViewBuilder
    private var carChips: some View {
        if service.liveRPM != nil || per100 != nil {
            HStack(spacing: 8) {
                if let rpm = service.liveRPM { chip("\(Int(rpm))", "об/мин") }
                if let per100 { chip(per100.short, "л/100") }
                Spacer()
            }
        }
    }

    private var messages: some View {
        VoiceStatusBanner()
    }

    private func chip(_ value: String, _ unit: String) -> some View {
        HStack(spacing: 4) {
            Text(value).font(.subheadline.weight(.bold).monospacedDigit())
            Text(unit).font(.caption)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.regularMaterial, in: Capsule())
    }

    // MARK: - Низ: кнопки и время прибытия

    private var sideButtons: some View {
        HStack {
            Spacer()
            VStack(spacing: 10) {
                roundButton("location.fill", tint: .white, foreground: .blue, label: "К машине на карте") {
                    model.recenter()
                }
                roundButton("play.rectangle.fill", tint: showVideo ? .red : .white,
                            foreground: showVideo ? .white : .red, label: "YouTube") {
                    if showVideo {
                        closeVideo()
                    } else {
                        YouTubeBrowser.shared.open(query: nil)
                        showVideo = true
                    }
                }
                roundButton(voice.isListening ? "waveform" : "mic.fill",
                            tint: voice.isListening ? .red : .blue, foreground: .white,
                            label: "Голосовая команда") {
                    voice.toggle()
                }
            }
        }
    }

    private func roundButton(_ icon: String, tint: Color, foreground: Color, label: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.title3.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(width: 50, height: 50)
                .background(tint, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
        }
        .accessibilityLabel(label)
    }

    private var bottomBar: some View {
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                if let seconds = model.remainingSeconds {
                    Text(Date().addingTimeInterval(seconds), style: .time)
                        .font(.system(size: 28, weight: .bold, design: .rounded).monospacedDigit())
                    HStack(spacing: 6) {
                        Text(CarFormat.duration(seconds))
                        if let meters = model.remainingMeters {
                            Text("·")
                            Text(meters >= 1000 ? "\((meters / 1000).short) км" : "\(Int(meters)) м")
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                } else {
                    Text(model.target.name)
                        .font(.headline)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Button {
                dismiss()
            } label: {
                Text("Завершить")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.red, in: Capsule())
            }
            .accessibilityLabel("Закончить навигацию")
        }
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity, minHeight: barHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
    }

    // MARK: - Видео

    private func closeVideo() {
        showVideo = false
        videoFull = false
        YouTubeBrowser.shared.pause()
    }

    /// Рамка окна видео в пределах экрана.
    private func videoFrame(in size: CGSize) -> CGRect {
        if videoFull { return CGRect(origin: .zero, size: size) }
        let width = min(max(videoW > 0 ? videoW : size.width - 24, 200), size.width)
        let height = min(max(videoH, 120), size.height - stripHeight)
        let x = min(max(videoX, 0), size.width - width)
        let y = min(max(videoY, 0), size.height - height - stripHeight)
        return CGRect(x: x, y: y, width: width, height: height + stripHeight)
    }

    private func videoPanel(in size: CGSize) -> some View {
        let frame = videoFrame(in: size)
        return VStack(spacing: 0) {
            speedStrip
                .frame(height: stripHeight)
                // За плашку окно перетаскивается.
                .gesture(DragGesture(coordinateSpace: .global)
                    .onChanged { value in
                        guard !videoFull else { return }
                        let start = dragStart ?? frame.origin
                        dragStart = start
                        videoX = start.x + value.translation.width
                        videoY = start.y + value.translation.height
                    }
                    .onEnded { _ in
                        dragStart = nil
                        videoX = videoFrame(in: size).minX
                        videoY = videoFrame(in: size).minY
                    })
            YouTubeWindow()
                .overlay(alignment: .bottomTrailing) {
                    if !videoFull { resizeHandle(frame: frame, in: size) }
                }
        }
        .frame(width: frame.width, height: frame.height)
        .clipShape(RoundedRectangle(cornerRadius: videoFull ? 0 : 14, style: .continuous))
        .shadow(radius: 8)
        .offset(x: frame.minX, y: frame.minY)
    }

    /// Уголок: тянуть, чтобы изменить размер окна.
    private func resizeHandle(frame: CGRect, in size: CGSize) -> some View {
        Image(systemName: "arrow.up.left.and.arrow.down.right")
            .font(.footnote.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 34, height: 34)
            .background(.black.opacity(0.6), in: Circle())
            .padding(6)
            .gesture(DragGesture(coordinateSpace: .global)
                .onChanged { value in
                    let start = sizeStart ?? CGSize(width: frame.width, height: frame.height - stripHeight)
                    sizeStart = start
                    videoX = frame.minX
                    videoY = frame.minY
                    videoW = min(max(start.width + value.translation.width, 200), size.width - frame.minX)
                    videoH = min(max(start.height + value.translation.height, 120),
                                 size.height - frame.minY - stripHeight)
                }
                .onEnded { _ in sizeStart = nil })
            .accessibilityLabel("Изменить размер окна")
    }

    /// Плашка над видео: скорость и превышение — видна всегда, пока открыто видео.
    private var speedStrip: some View {
        let speeding = model.speedingPercent != nil
        return HStack(spacing: 8) {
            Image(systemName: speeding ? "exclamationmark.triangle.fill" : "line.3.horizontal")
            Text(speed.map { "\(Int($0.rounded())) км/ч" } ?? "— км/ч")
                .font(.headline.monospacedDigit())
            if let percent = model.speedingPercent {
                Text("+\(Int(percent.rounded()))%")
                    .font(.subheadline.weight(.semibold))
            }
            if let step = model.step, let meters = step.meters {
                Image(systemName: step.icon).font(.subheadline.weight(.bold))
                Text(Self.distance(meters)).font(.subheadline.monospacedDigit())
            }
            Spacer(minLength: 0)
            Menu {
                Button("Главная YouTube", systemImage: "house") { YouTubeBrowser.shared.home() }
                Button("Войти в аккаунт Google", systemImage: "person.crop.circle") {
                    videoFull = true
                    YouTubeBrowser.shared.signIn()
                }
                Button("Назад", systemImage: "chevron.backward") { YouTubeBrowser.shared.webView.goBack() }
                Button("Обновить", systemImage: "arrow.clockwise") { YouTubeBrowser.shared.webView.reload() }
            } label: {
                Image(systemName: "ellipsis.circle").font(.headline).frame(width: 34, height: stripHeight)
            }
            Button {
                videoFull.toggle()
            } label: {
                Image(systemName: videoFull ? "arrow.down.right.and.arrow.up.left" : "arrow.up.backward.and.arrow.down.forward")
                    .font(.headline)
                    .frame(width: 34, height: stripHeight)
            }
            .accessibilityLabel(videoFull ? "Свернуть в окно" : "На весь экран")
            Button {
                closeVideo()
            } label: {
                Image(systemName: "xmark").font(.headline).frame(width: 34, height: stripHeight)
            }
            .accessibilityLabel("Закрыть видео")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .foregroundStyle(.white)
        .background(speeding ? Color.red : Color.black.opacity(0.9))
        .contentShape(Rectangle())
    }
}
