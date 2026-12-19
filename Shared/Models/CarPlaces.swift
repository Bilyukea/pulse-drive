import Foundation
import SwiftData

struct PlaceCategory: Identifiable, Hashable {
    let id: String
    let title: String
    let icon: String
}

/// Место, сохранённое владельцем: дом, работа, любимое кафе — для быстрого маршрута.
@Model
final class SavedPlace {
    var uid: String = UUID().uuidString
    var name: String = ""
    var address: String = ""
    var lat: Double = 0
    var lon: Double = 0
    /// Категория: см. `SavedPlace.categories`.
    var category: String = "star"
    var note: String = ""
    var created: Date = Date()
    /// Когда последний раз строили маршрут сюда — для сортировки «частые сверху».
    var lastUsed: Date?

    init(name: String, address: String, lat: Double, lon: Double, category: String = "star") {
        self.name = name
        self.address = address
        self.lat = lat
        self.lon = lon
        self.category = category
    }

    /// Категории мест.
    static let categories: [PlaceCategory] = [
        PlaceCategory(id: "home", title: "Дом", icon: "house.fill"),
        PlaceCategory(id: "work", title: "Работа", icon: "briefcase.fill"),
        PlaceCategory(id: "star", title: "Избранное", icon: "star.fill"),
        PlaceCategory(id: "food", title: "Еда", icon: "fork.knife"),
        PlaceCategory(id: "fuel", title: "Заправка", icon: "fuelpump.fill"),
        PlaceCategory(id: "shop", title: "Магазин", icon: "cart.fill"),
        PlaceCategory(id: "other", title: "Другое", icon: "mappin"),
    ]

    var icon: String { Self.categories.first { $0.id == category }?.icon ?? "mappin" }
    var categoryTitle: String { Self.categories.first { $0.id == category }?.title ?? "Другое" }
}

/// Где оставлена машина. Записывается сама в конце поездки и вручную кнопкой.
@Model
final class ParkingSpot {
    var uid: String = UUID().uuidString
    var date: Date = Date()
    var lat: Double = 0
    var lon: Double = 0
    var address: String = ""
    /// Заметка: этаж, сектор, «до 18:00».
    var note: String = ""
    /// Записано автоматически по концу поездки.
    var automatic: Bool = false
    // Lab 0.4 (D): подробности парковки. Новые поля с пустыми значениями — лёгкая миграция.
    var floor: String = ""
    var sector: String = ""
    @Attribute(.externalStorage) var photo: Data?
    /// До какого времени оплачено; напоминание — за 10 минут.
    var paidUntil: Date?
    /// Идентификатор запланированного напоминания (чтобы отменить при правке или выезде).
    var reminderID: String = ""
    /// Точность последней точки, м (если известна).
    var accuracy: Double?

    init(lat: Double, lon: Double, automatic: Bool, date: Date = Date()) {
        self.lat = lat
        self.lon = lon
        self.automatic = automatic
        self.date = date
    }
}
