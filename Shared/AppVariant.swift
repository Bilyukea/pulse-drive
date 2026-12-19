import Foundation

/// Какая это сборка: рабочая Pulse Drive или экспериментальная Pulse Drive Lab.
///
/// Все отличия Lab собраны здесь, чтобы код не обрастал условиями `#if LAB` по всем файлам.
/// В рабочей сборке `isLab == false`, `isDemo == false`, и каждое свойство возвращает прежнее значение.
enum AppVariant {
    #if LAB
    static let isLab = true
    #else
    static let isLab = false
    #endif

    /// Режим Lab: «Машина» — полное приложение, как рабочая Pulse Drive, плюс новые функции;
    /// «Демо» — для проверки без машины (без адаптера, фонового GPS, уведомлений и маршрутов Google).
    enum LabMode: String, CaseIterable, Identifiable {
        case car
        case demo

        var id: String { rawValue }
        var title: String { self == .demo ? "Демо (без машины)" : "Машина (полная версия)" }
    }

    /// С Lab 0.2.1 ключ новый: Lab — полноценное приложение, и после обновления все запускаются в режиме «Машина»,
    /// даже если раньше был выбран демо-режим (решение владельца 20).
    private static let modeKey = "lab.mode.v2"

    /// Режим, выбранный в настройках разработчика. Вступает в силу при следующем запуске:
    /// от него зависит, какой файл базы открыт.
    static var selectedMode: LabMode {
        get { LabMode(rawValue: UserDefaults.standard.string(forKey: modeKey) ?? "") ?? .car }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modeKey) }
    }

    /// Режим, с которым приложение запущено (фиксируется один раз на запуск).
    static let mode: LabMode = isLab ? selectedMode : .car

    /// Демо-режим Lab. В рабочей сборке всегда false.
    static var isDemo: Bool { isLab && mode == .demo }

    /// Отдельный файл базы для Lab: свой для демо и для машины, чтобы удаление демо не трогало реальные записи.
    /// В рабочей сборке nil — база лежит там же, где и раньше.
    static var storeURL: URL? {
        guard isLab,
              let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(mode == .demo ? "lab-demo.store" : "lab-car.store")
    }

    /// Имя файла черновика поездки.
    static var draftFileName: String {
        guard isLab else { return "car-trip-draft.json" }
        return mode == .demo ? "lab-demo-trip-draft.json" : "lab-car-trip-draft.json"
    }

    /// Папка очереди законченных поездок (B1): своя у рабочей сборки и у каждого режима Lab.
    static var tripQueueFolderName: String {
        guard isLab else { return "car-trip-queue" }
        return mode == .demo ? "lab-demo-trip-queue" : "lab-car-trip-queue"
    }

    /// Новый интерфейс (этапы C и D ТЗ и дальше): вкладки «Куда едем / Поездка / История / Авто», компактные приборы,
    /// облачный голос, аккумулятор. С 19.12.2026 — и в рабочей сборке (решение владельца 28): рабочая Pulse Drive
    /// получает весь интерфейс Lab, Lab остаётся тем же приложением плюс эксперименты.
    static var newInterface: Bool { true }

    /// Сколько маршрутов Google можно построить за день (у каждого приложения свой счётчик).
    static var dailyRouteLimit: Int { 30 }

    /// Серверы Overpass для камер. В Lab без maps.mail.ru: туда не должны уходить координаты машины.
    static func overpassServers(_ all: [String]) -> [String] {
        isLab ? all.filter { !$0.contains("mail.ru") } : all
    }

    /// Можно ли обращаться к Claude из приложения. С 17.12.2026 и в Lab тоже (решение владельца,
    /// docs/lab/DECISIONS.md, решение 11); без ключа голос по-прежнему разбирается правилами на телефоне.
    static var allowsClaude: Bool { true }

    /// Номер коммита, из которого собрана сборка (подставляется в Xcode Cloud).
    static var gitCommit: String {
        let value = (Bundle.main.object(forInfoDictionaryKey: "PDGitCommit") as? String ?? "")
            .trimmingCharacters(in: .whitespaces)
        return value.isEmpty || value.hasPrefix("$(") ? "—" : value
    }

    static var version: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "\(short) (\(build))"
    }
}
