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
    static var dailyLimit: Int { AppVariant.dailyRouteLimit }
    private static let countKey = "nav.routesToday"
    private static let dayKey = "nav.routesDay"

    static var routesToday: Int {
        let defaults = UserDefaults.standard
        let today = Day.start().timeIntervalSince1970
        return defaults.double(forKey: dayKey) == today ? defaults.integer(forKey: countKey) : 0
    }

    static var canRoute: Bool { !AppVariant.isDemo && routesToday < dailyLimit }

    static func countRoute() {
        let defaults = UserDefaults.standard
        let today = Day.start().timeIntervalSince1970
        defaults.set(today, forKey: dayKey)
        defaults.set(routesToday + 1, forKey: countKey)
    }

    // Журнал вызовов маршрутов (Lab, этап D «Квоты»).
    private static let logKey = "nav.routeLog"

    static var routeLog: RouteQuotaLog {
        get {
            guard let data = UserDefaults.standard.data(forKey: logKey),
                  let log = try? JSONDecoder().decode(RouteQuotaLog.self, from: data) else { return RouteQuotaLog() }
            return log
        }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: logKey) }
    }

    static func logCall(_ call: RouteCall) {
        guard AppVariant.newInterface else { return }
        var log = routeLog
        log.add(call)
        routeLog = log
    }

    static func logResult(session: String, result: String) {
        guard AppVariant.newInterface else { return }
        var log = routeLog
        log.finish(session: session, result: result)
        routeLog = log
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
final class NavigationModel: NSObject, ObservableObject, GMSNavigatorListener, GMSMapViewDelegate,
                             GMSRoadSnappedLocationProviderListener {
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
    /// Касания карты — по ним показывается панель управления.
    @Published var mapTaps = 0
    /// Профиль высот текущего маршрута; nil — ещё считается или не получен.
    @Published var elevation: ElevationProfile?
    private var elevationTask: Task<Void, Never>?
    /// Тема карты: 0 — авто (по подсказке навигатора: день или ночь), 1 — день, 2 — ночь.
    private var theme = 0
    private var cameraMarkers: [Int: GMSMarker] = [:]
    private var searchMarkers: [GMSMarker] = []
    // Lab: пройденная часть маршрута серым и масштаб по скорости.
    private var traveled = TraveledPath()
    private var traveledLine: GMSPolyline?
    private var speedZoom = SpeedZoom()
    private var snappedListening = false
    /// Подход к манёвру (его отмечает экран навигатора) — карта чуть ближе.
    var maneuverClose = false
    @Published private(set) var target: NavTarget
    /// Промежуточные точки — заезды по пути; конечный пункт остаётся `target`.
    @Published private(set) var stops: [NavTarget] = []
    /// Линия текущего маршрута — для поиска «по пути» и профиля высот.
    private(set) var routePath: [CLLocationCoordinate2D] = []
    /// Пошаговые данные приходят — остаток пути берём из них (до конечного пункта, а не до заезда).
    private var hasNavInfo = false
    weak var mapView: GMSMapView?
    /// Запись поездки начата навигатором (адаптера не было) — закончим её при выходе.
    private var startedManualTrip = false
    private var routed = false
    /// Для журнала квот: случайный номер сеанса и причина следующего построения маршрута.
    private let session = RouteQuotaLog.newSession()
    private var nextReason: RouteCall.Reason = .start

    init(target: NavTarget) {
        self.target = target
    }

    /// Карта создана: условия Google, затем маршрут.
    func attach(_ mapView: GMSMapView) {
        self.mapView = mapView
        mapView.delegate = self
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
        nextReason = .reroute
        target = newTarget
        stops = []
        routed = false
        phase = .starting
        step = nil
        nextStep = nil
        startRoute()
    }

    /// Заехать по пути: ближайшей промежуточной точкой, конечный пункт не меняется.
    func addStop(_ stop: NavTarget) {
        nextReason = .addStop
        stops.insert(stop, at: 0)
        routed = false
        startRoute()
    }

    func removeStop(_ stop: NavTarget) {
        nextReason = .removeStop
        stops.removeAll { $0.id == stop.id }
        routed = false
        startRoute()
    }

    /// Варианты из поиска — красными метками на карте; пустой список убирает метки.
    func showSearchResults(_ results: [RouteSearchResult]) {
        searchMarkers.forEach { $0.map = nil }
        searchMarkers = []
        guard let mapView, !results.isEmpty else {
            if phase == .guiding { mapView?.cameraMode = .following }
            return
        }
        var bounds = GMSCoordinateBounds()
        for (index, result) in results.enumerated() {
            let position = CLLocationCoordinate2D(latitude: result.lat, longitude: result.lon)
            let marker = GMSMarker(position: position)
            marker.title = "\(index + 1). \(result.name)"
            marker.icon = GMSMarker.markerImage(with: .systemRed)
            marker.map = mapView
            searchMarkers.append(marker)
            bounds = bounds.includingCoordinate(position)
        }
        if let here = CarTripService.shared.liveCoordinate { bounds = bounds.includingCoordinate(here) }
        // Показать все варианты разом; нижняя половина экрана занята списком.
        mapView.cameraMode = .free
        mapView.animate(with: GMSCameraUpdate.fit(bounds, with: UIEdgeInsets(top: 60, left: 50, bottom: 380, right: 50)))
    }

    /// Отступы карты: элементы Google (знак ограничения, спидометр, кнопка «к себе») не уходят под наши панели.
    func setPadding(top: CGFloat, bottom: CGFloat) {
        mapView?.padding = UIEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
    }

    /// Вернуть камеру к машине.
    func recenter() {
        mapView?.cameraMode = .following
    }

    /// Масштаб по скорости выключен — камера навигатора выбирает масштаб сама.
    func setSpeedZoom(_ on: Bool) {
        speedZoom = SpeedZoom()
        if !on { mapView?.followingZoomLevel = GMSNavigationNoFollowingZoomLevel }
    }

    /// Lab: слушать положение на дороге (для пройденного участка и масштаба по скорости).
    private func startSnappedUpdates() {
        guard AppVariant.newInterface, !snappedListening, let provider = mapView?.roadSnappedLocationProvider else { return }
        provider.add(self)
        provider.startUpdatingLocation()
        snappedListening = true
    }

    private func stopSnappedUpdates() {
        guard snappedListening, let provider = mapView?.roadSnappedLocationProvider else { return }
        provider.remove(self)
        provider.stopUpdatingLocation()
        snappedListening = false
    }

    func locationProvider(_ locationProvider: GMSRoadSnappedLocationProvider, didUpdate location: CLLocation) {
        guard let mapView, phase == .guiding else { return }
        // Пройденный участок — серой линией поверх синей линии маршрута.
        if traveled.add(lat: location.coordinate.latitude, lon: location.coordinate.longitude) {
            let path = GMSMutablePath()
            for point in traveled.points { path.add(CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon)) }
            if let line = traveledLine {
                line.path = path
            } else {
                let line = GMSPolyline(path: path)
                line.strokeColor = UIColor(white: 0.55, alpha: 0.95)
                line.strokeWidth = 9
                line.zIndex = 1000
                line.map = mapView
                traveledLine = line
            }
        }
        // Масштаб по скорости — только когда камера следует за машиной и настройка включена.
        let enabled = UserDefaults.standard.object(forKey: "nav.speedZoom") as? Bool ?? true
        guard enabled, mapView.cameraMode == .following else { return }
        let kmh = location.speed >= 0 ? location.speed * 3.6 : CarTripService.shared.liveSpeed
        if let zoom = speedZoom.update(speedKmh: kmh, maneuverClose: maneuverClose, now: Date()) {
            mapView.followingZoomLevel = zoom
        }
    }

    /// Голосовые подсказки Google: 0 — без звука, 1 — только важные (пробки, аварии, радары), 2 — все.
    func setVoice(_ level: Int) {
        let modes: [GMSNavigationVoiceGuidance] = [.silent, .alertsOnly, .alertsAndGuidance]
        mapView?.navigator?.voiceGuidance = modes[min(max(level, 0), 2)]
    }

    /// Стационарные камеры контроля скорости — метками на карте.
    func showCameras(_ cameras: [SpeedCamera]) {
        guard let mapView else { return }
        let ids = Set(cameras.map(\.id))
        for (id, marker) in cameraMarkers where !ids.contains(id) {
            marker.map = nil
            cameraMarkers[id] = nil
        }
        for camera in cameras where cameraMarkers[camera.id] == nil {
            let marker = GMSMarker(position: CLLocationCoordinate2D(latitude: camera.lat, longitude: camera.lon))
            marker.title = camera.limit.map { "Камера · \($0)" } ?? "Камера контроля скорости"
            marker.icon = GMSMarker.markerImage(with: .systemOrange)
            marker.map = mapView
            cameraMarkers[camera.id] = marker
        }
    }

    /// Вид карты: 0 — схема, 1 — спутник, 2 — гибрид, 3 — рельеф; пробки; тема (0 — авто, 1 — день, 2 — ночь).
    func setMapStyle(type: Int, traffic: Bool, theme: Int) {
        guard let mapView else { return }
        let types: [GMSMapViewType] = [.normal, .satellite, .hybrid, .terrain]
        mapView.mapType = types[min(max(type, 0), 3)]
        mapView.isTrafficEnabled = traffic
        self.theme = theme
        if theme != 0 { mapView.lightingMode = theme == 2 ? .lowLight : .normal }
    }

    /// Набор и сброс высоты от текущего места до конца маршрута.
    var climbAhead: (up: Double, down: Double)? {
        guard let elevation else { return nil }
        let travelled = max(0, elevation.length - (remainingMeters ?? elevation.length))
        return elevation.climb(from: travelled)
    }

    /// Линия маршрута изменилась — пересчитываем профиль высот.
    private func refreshElevation() {
        elevationTask?.cancel()
        let path = (mapView?.navigator?.routeLegs ?? []).compactMap(\.path).flatMap { path in
            (0..<path.count()).map { path.coordinate(at: $0) }
        }
        routePath = path
        guard path.count >= 2 else {
            elevation = nil
            return
        }
        elevationTask = Task { [weak self] in
            // Маршрут при перестроении приходит несколько раз подряд — ждём, пока успокоится.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            let profile = await RouteElevation.profile(for: path)
            guard !Task.isCancelled else { return }
            await MainActor.run { self?.elevation = profile }
        }
    }

    /// Ориентация карты: север сверху (вид сверху) или по ходу движения (с наклоном).
    func setNorthUp(_ northUp: Bool) {
        guard let mapView else { return }
        mapView.followingPerspective = northUp ? .topDownNorthUp : .tilted
        mapView.cameraMode = .following
    }

    private func startRoute() {
        guard let mapView, !routed else { return }
        guard GoogleNav.canRoute else {
            GoogleNav.logCall(RouteCall(at: Date(), reason: nextReason, session: session,
                                        result: AppVariant.isDemo ? "demo" : "limit", counted: false,
                                        countAfter: GoogleNav.routesToday))
            phase = .failed(AppVariant.isDemo
                ? "Демо-режим: маршруты Google выключены"
                : "Достигнут дневной предел: \(GoogleNav.dailyLimit) маршрутов")
            return
        }
        let waypoints = (stops + [target]).compactMap { point in
            GMSNavigationWaypoint(location: CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon),
                                  title: point.name)
        }
        guard waypoints.count == stops.count + 1 else {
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
        // Сообщения водителей на маршруте: аварии, полиция и мобильные радары, ремонт — значками и подсказками.
        let defaults = UserDefaults.standard
        setMapStyle(type: defaults.integer(forKey: "nav.mapType"),
                    traffic: defaults.object(forKey: "nav.traffic") as? Bool ?? true,
                    theme: defaults.integer(forKey: "nav.theme"))
        mapView.settings.showsIncidentCards = true
        mapView.navigator?.shouldDisplayPrompts = true
        mapView.navigator?.remove(self)
        mapView.navigator?.add(self)
        GoogleNav.countRoute()
        GoogleNav.logCall(RouteCall(at: Date(), reason: nextReason, session: session, result: "pending",
                                    counted: true, countAfter: GoogleNav.routesToday))
        let session = self.session
        mapView.navigator?.setDestinations(waypoints) { [weak self] status in
            GoogleNav.logResult(session: session, result: status == .OK ? "ok" : "status \(status.rawValue)")
            guard let self else { return }
            guard status == .OK else {
                self.phase = .failed(Self.describe(status))
                return
            }
            mapView.navigator?.isGuidanceActive = true
            self.setVoice(UserDefaults.standard.object(forKey: "nav.voice") as? Int ?? 2)
            mapView.followingPerspective = UserDefaults.standard.bool(forKey: "nav.northUp") ? .topDownNorthUp : .tilted
            mapView.cameraMode = .following
            self.phase = .guiding
            self.startSnappedUpdates()
            self.updateRemaining()
            self.refreshElevation()
            // Без адаптера поездка в журнал пишется по GPS.
            let service = CarTripService.shared
            if !service.isRecording {
                service.startManualTrip()
                self.startedManualTrip = true
            }
        }
    }

    private func updateRemaining() {
        guard !hasNavInfo, let navigator = mapView?.navigator else { return }
        let meters = navigator.distanceToNextDestination
        let seconds = navigator.timeToNextDestination
        remainingMeters = meters >= 0 && meters < CLLocationDistanceMax ? meters : nil
        remainingSeconds = seconds >= 0 && seconds.isFinite ? seconds : nil
    }

    /// Выход из навигатора.
    func finish() {
        elevationTask?.cancel()
        stopSnappedUpdates()
        traveledLine?.map = nil
        traveledLine = nil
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

    // MARK: - GMSMapViewDelegate

    func mapView(_ mapView: GMSMapView, didTapAt coordinate: CLLocationCoordinate2D) {
        mapTaps += 1
    }

    // MARK: - GMSNavigatorListener

    func navigator(_ navigator: GMSNavigator, didArriveAt waypoint: GMSNavigationWaypoint) {
        // Заезд по пути: едем дальше к следующей точке.
        if !stops.isEmpty {
            let name = stops.removeFirst().name
            _ = navigator.continueToNextDestination()
            navigator.isGuidanceActive = true
            Speaker.shared.say("Заезд: \(name). Дальше — \(stops.first?.name ?? target.name).")
            return
        }
        phase = .arrived
        step = nil
        nextStep = nil
        navigator.isGuidanceActive = false
        // Места нет среди сохранённых — спросить, сохранить ли (владелец, 19.12.2026).
        ArrivalPrompt.check(target)
    }

    func navigator(_ navigator: GMSNavigator, didUpdateRemainingTime time: TimeInterval) {
        updateRemaining()
    }

    func navigatorDidChangeRoute(_ navigator: GMSNavigator) {
        refreshElevation()
    }

    /// Навигатор подсказывает день или ночь (сумерки, тоннель) — в режиме «авто» следуем подсказке.
    func navigator(_ navigator: GMSNavigator, didChangeSuggestedLightingMode lightingMode: GMSNavigationLightingMode) {
        if theme == 0 { mapView?.lightingMode = lightingMode }
    }

    func navigator(_ navigator: GMSNavigator, didUpdateSpeedingPercentage percentageAboveLimit: CGFloat) {
        speedingPercent = percentageAboveLimit > 0 ? Double(percentageAboveLimit) : nil
        // Журнал превышений по данным Google — для статистики поездки.
        SpeedingStore.shared.recordGoogle(percent: Double(percentageAboveLimit))
    }

    /// Пошаговые данные маршрута — из них рисуется наша шапка.
    @objc(navigator:didUpdateNavInfo:)
    func navigator(_ navigator: GMSNavigator, didUpdate navInfo: GMSNavigationNavInfo) {
        isRerouting = navInfo.navState == .rerouting
        hasNavInfo = true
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
/// Два режима: «поиск» — обычная страница YouTube, «просмотр» — в окне только сам ролик.
final class YouTubeBrowser: NSObject, ObservableObject, WKNavigationDelegate, WKScriptMessageHandler {
    static let shared = YouTubeBrowser()

    let webView: WKWebView
    /// Идентификатор ролика, открытого на странице; nil — открыт поиск или лента.
    @Published private(set) var watchID: String?
    /// Нажата кнопка «на весь экран» в плеере YouTube — растёт счётчик.
    @Published private(set) var fullscreenTaps = 0
    /// В окне показывать только ролик.
    private(set) var watchOnly = false
    private var loaded = false
    private var urlWatch: NSKeyValueObservation?

    /// Стили режима «просмотр» и перехват полноэкранного режима: ролик разворачивается внутри окна,
    /// а не на весь экран телефона.
    private static let script = """
    (function () {
      var css = 'html.pd-watch,html.pd-watch body{background:#000!important;overflow:hidden!important}'
        + 'html.pd-watch #player-container-id{position:fixed!important;top:0!important;left:0!important;right:0!important;'
        + 'bottom:0!important;width:100vw!important;height:100vh!important;max-height:none!important;'
        + 'z-index:2147483000!important;background:#000!important;margin:0!important;transform:none!important}'
        + 'html.pd-watch #player-container-id #player,html.pd-watch #player-container-id #movie_player,'
        + 'html.pd-watch #player-container-id .html5-video-container{position:absolute!important;top:0!important;'
        + 'left:0!important;width:100%!important;height:100%!important;padding:0!important;max-height:none!important}'
        + 'html.pd-watch #player-container-id video{position:absolute!important;top:0!important;left:0!important;'
        + 'width:100%!important;height:100%!important;object-fit:contain!important}'
        + 'html.pd-watch ytm-mobile-topbar-renderer,html.pd-watch ytm-pivot-bar-renderer,'
        + 'html.pd-watch #header-bar{display:none!important}';
      function addStyle() {
        if (document.getElementById('pd-style')) { return; }
        var style = document.createElement('style');
        style.id = 'pd-style';
        style.textContent = css;
        (document.head || document.documentElement).appendChild(style);
      }
      addStyle();
      document.addEventListener('DOMContentLoaded', addStyle);
      window.pdWatch = function (on) {
        addStyle();
        document.documentElement.classList.toggle('pd-watch', !!on);
        window.dispatchEvent(new Event('resize'));
      };
      function tapped() {
        try { window.webkit.messageHandlers.pulse.postMessage('fullscreen'); } catch (e) {}
      }
      var video = HTMLVideoElement.prototype;
      video.webkitEnterFullscreen = tapped;
      video.webkitEnterFullScreen = tapped;
      Element.prototype.requestFullscreen = function () { tapped(); return Promise.resolve(); };
      Element.prototype.webkitRequestFullscreen = tapped;
      Element.prototype.webkitRequestFullScreen = tapped;
    })();
    """

    private override init() {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // Данные сайта (вход в аккаунт Google) хранятся на телефоне постоянно.
        configuration.websiteDataStore = .default()
        // Представляемся мобильным Safari: без этого Google не пускает ко входу в аккаунт.
        configuration.applicationNameForUserAgent = "Version/18.0 Mobile/15E148 Safari/604.1"
        configuration.userContentController.addUserScript(
            WKUserScript(source: Self.script, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        webView = WKWebView(frame: .zero, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = true
        webView.isOpaque = false
        webView.backgroundColor = .black
        super.init()
        configuration.userContentController.add(self, name: "pulse")
        webView.navigationDelegate = self
        // YouTube меняет адрес без перезагрузки страницы — следим за ним.
        urlWatch = webView.observe(\.url, options: [.new]) { [weak self] view, _ in
            DispatchQueue.main.async { self?.addressChanged(view.url) }
        }
    }

    private func addressChanged(_ url: URL?) {
        var id: String?
        if let url, url.host?.hasSuffix("youtube.com") == true {
            if url.path == "/watch" {
                id = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "v" }?.value
            } else if url.path.hasPrefix("/shorts/") {
                id = url.lastPathComponent
            }
        }
        if id != watchID { watchID = id }
        apply()
    }

    /// Показывать только ролик (режим «просмотр») или всю страницу (режим «поиск»).
    func setWatchOnly(_ on: Bool) {
        watchOnly = on
        apply()
    }

    private func apply() {
        webView.scrollView.isScrollEnabled = !(watchOnly && watchID != nil)
        webView.evaluateJavaScript("window.pdWatch && window.pdWatch(\(watchOnly && watchID != nil))")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        apply()
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.body as? String == "fullscreen" { fullscreenTaps += 1 }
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

    /// Продолжить ролик, который приложение само поставило на паузу (после голосовой команды или рассказа гида).
    func play() {
        guard watchID != nil else { return }
        webView.evaluateJavaScript("document.querySelectorAll('video').forEach(function (v) { v.play(); });")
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
/// Окно YouTube: в режиме «поиск» — страница YouTube на весь экран, в режиме «просмотр» — маленькое окно
/// только с роликом; его перетаскивают за верхнюю плашку и меняют размер за нижний правый угол.
/// На плашке всегда видны скорость и превышение.
struct CarNavigationView: View {
    @StateObject private var model: NavigationModel
    @ObservedObject private var voice = VoiceCommander.shared
    @ObservedObject private var router = AppRouter.shared
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var browser = YouTubeBrowser.shared
    @State private var showVideo = false
    /// Режим «поиск»: страница YouTube на весь экран. Иначе «просмотр»: окно только с роликом.
    @State private var videoFull = true
    @AppStorage("nav.northUp") private var northUp = false
    /// Lab: масштаб карты по скорости (быстрее — дальше, у манёвра — ближе).
    @AppStorage("nav.speedZoom") private var speedZoom = true
    /// Голосовые подсказки: 0 — без звука, 1 — только важные, 2 — все.
    @AppStorage("nav.voice") private var voiceLevel = 2
    /// Вид карты: 0 — схема, 1 — спутник, 2 — гибрид, 3 — рельеф.
    @AppStorage("nav.mapType") private var mapType = 0
    @AppStorage("nav.traffic") private var traffic = true
    /// Тема карты: 0 — авто, 1 — день, 2 — ночь.
    @AppStorage("nav.theme") private var theme = 0
    @ObservedObject private var guide = TourGuide.shared
    @ObservedObject private var radar = RadarWatch.shared
    /// Панель управления (подсказки, ориентация, «Завершить») показывается по касанию карты и сама прячется.
    @State private var panelShown = false
    @State private var searchShown = false
    /// Параметры движения поверх карты: включаются кнопкой, набор выбирается долгим нажатием на неё.
    @AppStorage("nav.gaugesShown") private var gaugesShown = false
    @State private var gaugePickerShown = false
    @State private var searchText = ""
    @State private var panelTask: Task<Void, Never>?
    /// Положение (левый верхний угол) и размер окна видео — запоминаются между поездками.
    @AppStorage("pip.x") private var videoX = 12.0
    @AppStorage("pip.y") private var videoY = 112.0
    @AppStorage("pip.w") private var videoW = 0.0
    /// 0 — высота по ширине, 16:9.
    @AppStorage("pip.h") private var videoH = 0.0
    @State private var dragStart: CGPoint?
    @State private var sizeStart: CGSize?
    /// Lab: сворачивание приборов на подходе к манёвру (C2).
    @State private var collapse = ManeuverCollapse()
    @State private var gaugesCollapsed = false

    private let stripHeight: CGFloat = 40
    private let barHeight: CGFloat = 64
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
                Color.black.ignoresSafeArea()
                // Карта заканчивается над нижней панелью: машина и знак ограничения не прячутся под ней.
                GoogleNavigationMap(model: model)
                    .ignoresSafeArea(edges: [.top, .horizontal])
                    .padding(.bottom, barHeight)

                VStack(spacing: 0) {
                    VStack(spacing: 8) {
                        header
                        if let warning = radar.warning { radarBanner(warning) }
                        messages
                        // Параметры слева и кнопки справа делят одну высоту — друг друга не выталкивают.
                        HStack(alignment: .top, spacing: 0) {
                            if AppVariant.newInterface {
                                if gaugesShown { CompactGaugeBar(collapsed: gaugesCollapsed) }
                            } else if gaugesShown {
                                GaugeOverlay()
                            }
                            Spacer(minLength: 0)
                            // Кнопки и панель появляются по касанию карты; микрофон остаётся, пока слушает.
                            if panelShown || voice.isListening || guide.phase != .idle {
                                VStack(spacing: 0) {
                                    Spacer(minLength: 0)
                                    sideButtons
                                }
                            }
                        }
                        .frame(maxHeight: .infinity)
                        if panelShown { controlPanel }
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
                    infoBar
                }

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
                model.setPadding(top: headerHeight + 8, bottom: 0)
            }
            radar.start()
            revealPanel()
        }
        .onChange(of: model.remainingSeconds) { _, _ in publishStatus() }
        // Lab: у близкого манёвра вторичные показатели сворачиваются, а гид и видео уступают подсказке.
        .onChange(of: model.step) { _, step in updateCollapse(step) }
        .onChange(of: model.remainingMeters) { _, _ in publishStatus() }
        .onChange(of: model.mapTaps) { _, _ in
            panelShown ? hidePanel() : revealPanel()
        }
        .onChange(of: radar.cameras) { _, cameras in
            model.showCameras(cameras)
        }
        // Голосом: «заедем на заправку Orlen» — варианты на выбор, конечный пункт остаётся.
        .onChange(of: router.searchRequest?.id) { _, _ in
            guard let request = router.searchRequest else { return }
            router.searchRequest = nil
            searchText = request.query
            searchShown = true
        }
        .sheet(isPresented: $searchShown) {
            RouteSearchSheet(
                query: searchText, near: service.liveCoordinate, routePath: model.routePath,
                destination: CLLocationCoordinate2D(latitude: model.target.lat, longitude: model.target.lon),
                onResults: { model.showSearchResults($0) },
                onStop: { model.addStop(NavTarget(name: $0.name, lat: $0.lat, lon: $0.lon)) },
                onDestination: { model.reroute(to: NavTarget(name: $0.name, lat: $0.lat, lon: $0.lon)) })
                .presentationDetents([.medium, .large])
                .presentationBackgroundInteraction(.enabled(upThrough: .medium))
        }
        .sheet(isPresented: $gaugePickerShown) {
            if AppVariant.newInterface {
                GaugeProfilePicker().presentationDetents([.medium, .large])
            } else {
                GaugePicker().presentationDetents([.medium, .large])
            }
        }
        .onDisappear {
            if gaugesCollapsed { AudioCoordinator.shared.ended(.navigation) }
            model.finish()
            voice.stop()
            radar.stop()
            guide.stop()
            Speaker.shared.stop()
            panelTask?.cancel()
            browser.pause()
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
                openVideo(query: request.query)
            }
        }
        // Выбран ролик — окно сворачивается в «просмотр»; ролик закрыт — возвращается «поиск».
        .onChange(of: browser.watchID) { _, id in
            setVideoMode(search: id == nil)
        }
        // Кнопка «на весь экран» в плеере YouTube разворачивает ролик внутри окна, а не на весь телефон.
        .onChange(of: browser.fullscreenTaps) { _, _ in
            if browser.watchID != nil { setVideoMode(search: !videoFull) }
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

    private var messages: some View {
        VStack(spacing: 6) {
            VoiceStatusBanner()
            GuideBanner()
        }
    }

    /// Впереди стационарная камера контроля скорости.
    private func radarBanner(_ text: String) -> some View {
        Label(text, systemImage: "camera.fill")
            .font(.headline)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .foregroundStyle(.black)
    }

    // MARK: - Низ: кнопки и время прибытия

    private var sideButtons: some View {
        HStack {
            Spacer()
            VStack(spacing: 8) {
                roundButton(guide.phase == .idle ? "building.columns.fill" : "stop.fill",
                            tint: guide.phase == .idle ? .white : .orange,
                            foreground: guide.phase == .idle ? .orange : .white,
                            label: "Гид: что интересного рядом") {
                    guide.toggle()
                }
                // Нажатие — показать или скрыть параметры, долгое нажатие — выбрать, какие.
                Image(systemName: "gauge.with.dots.needle.67percent")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(gaugesShown ? Color.white : Color.purple)
                    .frame(width: 54, height: 54)
                    .background(gaugesShown ? Color.purple : Color.white, in: Circle())
                    .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
                    .onTapGesture {
                        gaugesShown.toggle()
                        revealPanel()
                    }
                    .onLongPressGesture(minimumDuration: 0.5) {
                        gaugesShown = true
                        gaugePickerShown = true
                    }
                    .accessibilityLabel("Параметры движения на карте")
                    .accessibilityAddTraits(.isButton)
                roundButton("magnifyingglass", tint: .white, foreground: .blue, label: "Поиск по карте") {
                    searchText = ""
                    searchShown = true
                }
                roundButton("location.fill", tint: .white, foreground: .blue, label: "К машине на карте") {
                    model.recenter()
                }
                roundButton("play.rectangle.fill", tint: showVideo ? .red : .white,
                            foreground: showVideo ? .white : .red, label: "YouTube") {
                    if showVideo {
                        closeVideo()
                    } else {
                        openVideo(query: nil)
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
                .font(.title2.weight(.semibold))
                .foregroundStyle(foreground)
                .frame(width: 54, height: 54)
                .background(tint, in: Circle())
                .shadow(color: .black.opacity(0.25), radius: 4, y: 2)
        }
        .accessibilityLabel(label)
    }

    /// Узкая строка под картой: прибытие, время в пути, остаток пути, скорость. Видна всегда.
    private var infoBar: some View {
        HStack(spacing: 10) {
            if let seconds = model.remainingSeconds {
                Text(Date().addingTimeInterval(seconds), style: .time)
                    .font(.system(size: 32, weight: .heavy, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.green)
                VStack(alignment: .leading, spacing: 0) {
                    Text(CarFormat.duration(seconds))
                    if let meters = model.remainingMeters {
                        Text(meters >= 1000 ? "\((meters / 1000).short) км" : "\(Int(meters)) м")
                    }
                }
                .font(.headline.monospacedDigit())
            } else {
                Text(model.target.name).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let climb = model.climbAhead, climb.up >= 1 {
                Text("↑\(Self.height(climb.up))")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Набор высоты впереди \(Self.height(climb.up))")
            }
            Text(speed.map { "\(Int($0.rounded())) км/ч" } ?? "— км/ч")
                .font(.system(size: 30, weight: .heavy, design: .rounded).monospacedDigit())
                .foregroundStyle(model.speedingPercent != nil ? Color.red : Color.white)
        }
        .font(.headline.monospacedDigit())
        .foregroundStyle(.white)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .padding(.horizontal, 18)
        .frame(maxWidth: .infinity)
        .frame(height: barHeight)
        .background(Color.black)
        .environment(\.colorScheme, .dark)
        .contentShape(Rectangle())
        .onTapGesture { panelShown ? hidePanel() : revealPanel() }
    }

    /// Панель управления: появляется по касанию карты или нижней строки и прячется сама.
    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                panelButton(["speaker.slash.fill", "speaker.badge.exclamationmark.fill", "speaker.wave.2.fill"][voiceLevel],
                            ["Без звука", "Важные", "Все"][voiceLevel], label: "Голосовые подсказки") {
                    voiceLevel = (voiceLevel + 2) % 3
                    model.setVoice(voiceLevel)
                    revealPanel()
                }
                panelButton(northUp ? "location.north.circle.fill" : "location.north.line.fill",
                            northUp ? "Север" : "По ходу", label: "Ориентация карты") {
                    northUp.toggle()
                    model.setNorthUp(northUp)
                    revealPanel()
                }
                if AppVariant.newInterface {
                    panelButton(speedZoom ? "plus.magnifyingglass" : "minus.magnifyingglass",
                                speedZoom ? "По скорости" : "Масштаб: авто", label: "Масштаб карты по скорости") {
                        speedZoom.toggle()
                        model.setSpeedZoom(speedZoom)
                        revealPanel()
                    }
                }
                mapMenu
                Spacer(minLength: 0)
            }
            ForEach(model.stops) { stop in
                HStack(spacing: 8) {
                    Label("Заезд: \(stop.name)", systemImage: "mappin.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Button {
                        model.removeStop(stop)
                        revealPanel()
                    } label: {
                        Image(systemName: "xmark.circle.fill").font(.title3).foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("Убрать заезд")
                }
            }
            HStack(spacing: 8) {
                elevationSummary
                Spacer(minLength: 0)
                // «Трек»: маршрут и подсказки продолжаются, а на экране — вкладка «Поездка» с треком.
                Button {
                    hidePanel()
                    router.navMinimized = true
                    router.selectedTab = .trip
                } label: {
                    Label("Трек", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(height: 46)
                        .background(Color(.secondarySystemBackground), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Показать трек, навигация продолжается")
                Button {
                    router.navMinimized = false
                    router.navTarget = nil
                } label: {
                    Text("Завершить")
                        .font(.headline)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(height: 46)
                        .background(.red, in: Capsule())
                }
                .accessibilityLabel("Закончить навигацию")
            }
        }
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    /// Вид карты, пробки и тема.
    private var mapMenu: some View {
        Menu {
            Picker("Вид", selection: Binding(get: { mapType }, set: { mapType = $0; applyMapStyle() })) {
                Label("Схема", systemImage: "map").tag(0)
                Label("Спутник", systemImage: "globe.europe.africa.fill").tag(1)
                Label("Гибрид", systemImage: "square.2.layers.3d").tag(2)
                Label("Рельеф", systemImage: "mountain.2").tag(3)
            }
            Toggle(isOn: Binding(get: { traffic }, set: { traffic = $0; applyMapStyle() })) {
                Label("Пробки", systemImage: "car.2.fill")
            }
            Picker("Тема", selection: Binding(get: { theme }, set: { theme = $0; applyMapStyle() })) {
                Label("Авто", systemImage: "circle.lefthalf.filled").tag(0)
                Label("День", systemImage: "sun.max").tag(1)
                Label("Ночь", systemImage: "moon").tag(2)
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "map.fill")
                Text("Карта").lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 12)
            .frame(height: 46)
            .background(Color(.secondarySystemBackground), in: Capsule())
        }
        // Пока открыто меню, панель не прячется.
        .simultaneousGesture(TapGesture().onEnded { revealPanel(seconds: 20) })
        .accessibilityLabel("Вид карты")
    }

    private func applyMapStyle() {
        model.setMapStyle(type: mapType, traffic: traffic, theme: theme)
        revealPanel()
    }

    /// Набор и сброс высоты: впереди и по всему маршруту.
    @ViewBuilder
    private var elevationSummary: some View {
        if let profile = model.elevation, let ahead = model.climbAhead {
            let total = profile.climb()
            VStack(alignment: .leading, spacing: 1) {
                Text("Впереди ↑\(Self.height(ahead.up)) ↓\(Self.height(ahead.down))")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                Text("Весь маршрут ↑\(Self.height(total.up)) ↓\(Self.height(total.down))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
        } else if model.phase == .guiding {
            Label("Считаю перепад высот…", systemImage: "mountain.2")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// 1234 → «1234 м»
    private static func height(_ meters: Double) -> String {
        "\(Int(meters.rounded())) м"
    }

    private func panelButton(_ icon: String, _ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).lineLimit(1)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(height: 46)
            .background(Color(.secondarySystemBackground), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Строка для плашки свёрнутого навигатора.
    private func updateCollapse(_ step: NavStep?) {
        guard AppVariant.newInterface else { return }
        let id = step.map { "\($0.icon)|\($0.road)|\($0.instruction)" }
        let collapsed = collapse.update(stepID: model.phase == .guiding ? id : nil, meters: step?.meters, speedKmh: speed)
        guard collapsed != gaugesCollapsed else { return }
        gaugesCollapsed = collapsed
        model.maneuverClose = collapsed
        if collapsed {
            AudioCoordinator.shared.began(.navigation)
        } else {
            AudioCoordinator.shared.ended(.navigation)
        }
    }

    private func publishStatus() {
        var parts: [String] = []
        if let seconds = model.remainingSeconds {
            parts.append(Date().addingTimeInterval(seconds).formatted(date: .omitted, time: .shortened))
            parts.append(CarFormat.duration(seconds))
        }
        if let meters = model.remainingMeters {
            parts.append(meters >= 1000 ? "\((meters / 1000).short) км" : "\(Int(meters)) м")
        }
        router.navStatus = parts.joined(separator: " · ")
    }

    private func revealPanel(seconds: Double = 10) {
        withAnimation { panelShown = true }
        panelTask?.cancel()
        panelTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            withAnimation { panelShown = false }
        }
    }

    private func hidePanel() {
        panelTask?.cancel()
        withAnimation { panelShown = false }
    }

    // MARK: - Видео

    private func openVideo(query: String?) {
        browser.open(query: query)
        // Есть открытый ролик и не просили искать — сразу «просмотр», иначе «поиск».
        let searching = !(query ?? "").isEmpty || browser.watchID == nil
        setVideoMode(search: searching)
        showVideo = true
        AudioCoordinator.shared.began(.media)
    }

    private func closeVideo() {
        showVideo = false
        browser.pause()
        AudioCoordinator.shared.stopped(.media)
    }

    /// «Поиск» — страница целиком на весь экран; «просмотр» — в окне только ролик.
    private func setVideoMode(search: Bool) {
        videoFull = search
        browser.setWatchOnly(!search)
    }

    /// Рамка окна видео в пределах экрана.
    private func videoFrame(in size: CGSize) -> CGRect {
        if videoFull { return CGRect(origin: .zero, size: size) }
        let width = min(max(videoW > 0 ? videoW : size.width - 24, 200), size.width)
        let height = min(max(videoH > 0 ? videoH : width * 9 / 16, 120), size.height - stripHeight)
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
                Button("Главная YouTube", systemImage: "house") {
                    setVideoMode(search: true)
                    browser.home()
                }
                Button("Войти в аккаунт Google", systemImage: "person.crop.circle") {
                    setVideoMode(search: true)
                    browser.signIn()
                }
                Button("Назад", systemImage: "chevron.backward") { browser.webView.goBack() }
                Button("Обновить", systemImage: "arrow.clockwise") { browser.webView.reload() }
            } label: {
                Image(systemName: "ellipsis.circle").font(.headline).frame(width: 34, height: stripHeight)
            }
            if videoFull {
                // «Просмотр» доступен, когда на странице открыт ролик.
                if browser.watchID != nil {
                    Button {
                        setVideoMode(search: false)
                    } label: {
                        Image(systemName: "pip.enter").font(.headline).frame(width: 34, height: stripHeight)
                    }
                    .accessibilityLabel("Просмотр: ролик в окне")
                }
            } else {
                Button {
                    setVideoMode(search: true)
                } label: {
                    Image(systemName: "magnifyingglass").font(.headline).frame(width: 34, height: stripHeight)
                }
                .accessibilityLabel("Поиск на YouTube")
            }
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
        .background(speeding ? Color.red : Color.black)
        .contentShape(Rectangle())
    }
}
