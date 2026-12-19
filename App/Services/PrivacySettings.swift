import Foundation

/// Конфиденциальность (D): какие внешние сервисы получают данные и что можно выключить.
/// По умолчанию всё включено, как раньше; выключенный сервис просто не вызывается — локальная запись поездок,
/// журнал и разбор команд правилами на телефоне работают.
enum PrivacySettings {
    enum Feature: String, CaseIterable, Identifiable {
        case onlineGuide = "privacy.onlineGuide"
        case cameras = "privacy.cameras"
        case elevation = "privacy.elevation"
        case cloudVoice = "privacy.cloudVoice"
        case speedLimits = "privacy.speedLimits"

        var id: String { rawValue }

        var title: String {
            switch self {
            case .onlineGuide: return "Онлайн-гид"
            case .cameras: return "Камеры на дороге"
            case .elevation: return "Высоты по маршруту"
            case .cloudVoice: return "Облачный разбор речи"
            case .speedLimits: return "Ограничения скорости"
            }
        }

        var detail: String {
            switch self {
            case .onlineGuide:
                return "Википедия (pl/ru/en), OpenStreetMap (Overpass) и Claude с поиском в сети. Передаются координаты места, где вы сейчас."
            case .cameras:
                return "OpenStreetMap (серверы Overpass; в Lab без maps.mail.ru). Передаётся участок карты вокруг машины."
            case .elevation:
                return "Open-Meteo. Передаются точки линии маршрута."
            case .speedLimits:
                return "OpenStreetMap (серверы Overpass). После поездки передаётся линия её трека (до 120 точек), чтобы узнать ограничения скорости на дорогах. Выключено — превышения не считаются."
            case .cloudVoice where AppVariant.newInterface:
                return "Claude (Anthropic) разбирает фразу и может уточнить место; запись фразы распознаёт выбранное облако (Google Cloud или OpenAI, «Авто → Голос»), текст на лету — Apple. Выключено: команды разбираются правилами на телефоне, речь — на устройстве. Облачный голос гида от этого переключателя не зависит: в облако уходит только текст рассказа."
            case .cloudVoice:
                return "Claude (Anthropic) разбирает фразу и может уточнить место; распознавание Apple — на серверах Apple. Выключено: команды разбираются правилами на телефоне, речь — на устройстве, если iPhone это умеет (на устройстве распознавание может обрывать фразу на паузе)."
            }
        }
    }

    static func isEnabled(_ feature: Feature) -> Bool {
        UserDefaults.standard.object(forKey: feature.rawValue) as? Bool ?? true
    }

    /// Поставщики, без которых нет основных функций (выключаются только отказом от функции).
    static let required: [(name: String, purpose: String, data: String)] = [
        ("Google Navigation SDK", "встроенный навигатор и пробки", "точка назначения, положение во время навигации"),
        ("Apple (карты и адреса)", "поиск мест, адреса парковки и поездок", "текст поиска, координаты для адреса"),
        ("Apple TestFlight", "установка сборок Lab", "отчёты о сбоях, если разрешены в TestFlight"),
    ]
}
