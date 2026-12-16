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

struct PulseDriveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartCarTripIntent(),
            phrases: ["Начни поездку в \(.applicationName)", "Запиши поездку в \(.applicationName)"],
            shortTitle: "Поездка",
            systemImageName: "car.fill")
        AppShortcut(
            intent: SaveParkingIntent(),
            phrases: ["Запомни парковку в \(.applicationName)"],
            shortTitle: "Парковка",
            systemImageName: "parkingsign.circle")
    }
}
