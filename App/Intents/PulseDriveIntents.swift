import AppIntents

/// Для автоматизации «при подключении к Bluetooth машины»: будит журнал пробегов.
struct StartCarTripIntent: AppIntent {
    static let title: LocalizedStringResource = "Начать поездку"
    static let description = IntentDescription("Будит Pulse Drive: приложение соединяется с адаптером OBD2 и начинает запись, когда работает двигатель.")

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard CarPrefs.isEnabled, OBDLink.savedAdapterID != nil else {
            return .result(dialog: "Журнал пробегов не настроен: включите его и сопрягите адаптер в Pulse Drive.")
        }
        CarTripService.shared.wake()
        // Даём адаптеру несколько секунд на соединение, пока система не усыпила приложение.
        try? await Task.sleep(nanoseconds: 5_000_000_000)
        return .result(dialog: "\(CarTripService.shared.status)")
    }
}

/// Записать текущее место как парковку — для кнопки действия или автоматизации «при отключении от машины».
struct SaveParkingIntent: AppIntent {
    static let title: LocalizedStringResource = "Запомнить парковку"
    static let description = IntentDescription("Запоминает текущее место как место, где оставлена машина.")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        CarTripService.shared.startMonitoring()
        for _ in 0..<20 where CarTripService.shared.liveCoordinate == nil {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        defer { CarTripService.shared.stopMonitoring() }
        guard CarTripService.shared.liveCoordinate != nil else {
            return .result(dialog: "Не удалось определить место — нет геопозиции.")
        }
        CarTripService.shared.saveParkingHere()
        return .result(dialog: "Парковка запомнена.")
    }
}

/// «Привет, Siri, едем домой в Pulse Drive» — навигатор до места с категорией «Дом».
struct GoHomeIntent: AppIntent {
    static let title: LocalizedStringResource = "Едем домой"
    static let description = IntentDescription("Строит маршрут домой (сохранённое место с категорией «Дом»).")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        guard let found = await PlaceResolver.resolve("домой", near: CarTripService.shared.liveCoordinate) else {
            return .result(dialog: "Дом не сохранён: добавьте место с категорией «Дом» в Pulse Drive.")
        }
        AppRouter.shared.navigate(name: found.name, lat: found.lat, lon: found.lon)
        return .result(dialog: "Едем: \(found.name)")
    }
}

/// «Привет, Siri, проложи маршрут в Pulse Drive» — Siri спросит, куда.
struct NavigateIntent: AppIntent {
    static let title: LocalizedStringResource = "Проложить маршрут"
    static let description = IntentDescription("Ищет место среди сохранённых и на карте и открывает навигатор.")
    static let openAppWhenRun = true

    @Parameter(title: "Куда", requestValueDialog: "Куда едем?")
    var destination: String

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        CarTripService.shared.startMonitoring()
        defer { CarTripService.shared.stopMonitoring() }
        guard let found = await PlaceResolver.resolve(destination, near: CarTripService.shared.liveCoordinate) else {
            return .result(dialog: "Не нашла «\(destination)».")
        }
        AppRouter.shared.navigate(name: found.name, lat: found.lat, lon: found.lon)
        return .result(dialog: "Едем: \(found.name)")
    }
}

/// «Привет, Siri, слушай Pulse Drive» или кнопка действия — Siri только открывает приложение,
/// а фразу слушает и разбирает сам Pulse Drive (речь — на устройстве, смысл — Claude).
struct VoiceCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Голосовая команда"
    static let description = IntentDescription("Открывает Pulse Drive и слушает команду: «поехали домой», «ближайшая заправка», «запомни парковку», «включи на ютубе …».")
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        // Небольшая пауза: приложение успевает выйти на экран, а Siri — освободить микрофон.
        VoiceCommander.shared.listen(after: 0.8)
        return .result()
    }
}

// В Lab фразы Siri не регистрируются: имя «Pulse Drive Lab» начинается с «Pulse Drive»,
// и Siri могла бы отправить команду водителя не в то приложение. Команды Lab — кнопкой микрофона.
#if !LAB
struct PulseDriveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: VoiceCommandIntent(),
            phrases: ["Слушай \(.applicationName)", "Команда \(.applicationName)"],
            shortTitle: "Команда",
            systemImageName: "mic.fill")
        AppShortcut(
            intent: StartCarTripIntent(),
            phrases: ["Начни поездку в \(.applicationName)", "Запиши поездку в \(.applicationName)"],
            shortTitle: "Поездка",
            systemImageName: "car.fill")
        AppShortcut(
            intent: GoHomeIntent(),
            phrases: ["Едем домой в \(.applicationName)", "Домой в \(.applicationName)"],
            shortTitle: "Домой",
            systemImageName: "house.fill")
        AppShortcut(
            intent: NavigateIntent(),
            phrases: ["Проложи маршрут в \(.applicationName)", "Навигация в \(.applicationName)"],
            shortTitle: "Маршрут",
            systemImageName: "arrow.triangle.turn.up.right.circle.fill")
        AppShortcut(
            intent: SaveParkingIntent(),
            phrases: ["Запомни парковку в \(.applicationName)"],
            shortTitle: "Парковка",
            systemImageName: "parkingsign.circle")
    }
}
#endif
