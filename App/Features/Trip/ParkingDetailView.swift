import SwiftUI
import SwiftData
import PhotosUI
import UserNotifications

/// Напоминание об окончании оплаты парковки (D): локальное уведомление за 10 минут до срока.
/// При правке срока или выезде прежнее напоминание отменяется.
@MainActor
enum ParkingReminders {
    static func reschedule(_ spot: ParkingSpot) {
        let center = UNUserNotificationCenter.current()
        if !spot.reminderID.isEmpty {
            center.removePendingNotificationRequests(withIdentifiers: [spot.reminderID])
            spot.reminderID = ""
        }
        guard let fire = ParkingRules.reminderDate(paidUntil: spot.paidUntil, now: Date()),
              let paidUntil = spot.paidUntil else { return }
        let id = "parking.\(spot.uid).\(Int(paidUntil.timeIntervalSince1970))"
        spot.reminderID = id
        let content = UNMutableNotificationContent()
        content.title = "Оплата парковки заканчивается"
        content.body = "Оплачено до \(paidUntil.formatted(date: .omitted, time: .shortened))"
            + (spot.address.isEmpty ? "" : " · \(spot.address)")
        content.sound = .default
        let seconds = max(1, fire.timeIntervalSinceNow)
        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: seconds, repeats: false)
        Task {
            _ = await NotificationService.requestAuthorization()
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }

    /// Выезд со стоянки: отменить напоминание последней парковки.
    static func cancelLatest() {
        let context = MainStore.shared.container.mainContext
        var descriptor = FetchDescriptor<ParkingSpot>(sortBy: [SortDescriptor(\.date, order: .reverse)])
        descriptor.fetchLimit = 1
        guard let spot = (try? context.fetch(descriptor))?.first, !spot.reminderID.isEmpty else { return }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [spot.reminderID])
        spot.reminderID = ""
        try? context.save()
    }
}

/// Подробности парковки (D): дата и точность точки, этаж, сектор, фото, оплата с напоминанием.
struct ParkingDetailView: View {
    @Bindable var spot: ParkingSpot
    @Environment(\.modelContext) private var context
    @State private var photoItem: PhotosPickerItem?
    @State private var paid = false

    var body: some View {
        Form {
            Section {
                LabeledContent("Записано", value: spot.date.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Как", value: spot.automatic ? "Само, в конце поездки" : "Вручную")
                LabeledContent("Точность точки", value: spot.accuracy.map { "±\(Int($0.rounded())) м" } ?? "неизвестна")
                if !spot.address.isEmpty { LabeledContent("Адрес", value: spot.address) }
                Button {
                    RouteLauncher.open(lat: spot.lat, lon: spot.lon, name: "Машина", walking: true)
                } label: {
                    Label("Пешком к машине", systemImage: "figure.walk")
                        .frame(minHeight: PulseStyle.tap)
                }
            }
            Section("Где именно") {
                TextField("Этаж", text: $spot.floor)
                TextField("Сектор, ряд, место", text: $spot.sector)
                TextField("Заметка", text: $spot.note, axis: .vertical)
            }
            Section("Фото") {
                if let data = spot.photo, let image = UIImage(data: data) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Фото места парковки")
                    Button("Удалить фото", role: .destructive) { spot.photo = nil }
                }
                PhotosPicker(selection: $photoItem, matching: .images) {
                    Label(spot.photo == nil ? "Добавить фото" : "Заменить фото", systemImage: "camera")
                        .frame(minHeight: PulseStyle.tap)
                }
            }
            Section {
                Toggle("Платная парковка", isOn: $paid)
                if paid {
                    DatePicker("Оплачено до", selection: Binding(
                        get: { spot.paidUntil ?? Date().addingTimeInterval(3600) },
                        set: { spot.paidUntil = $0 }),
                               in: Date()..., displayedComponents: [.date, .hourAndMinute])
                }
            } header: {
                Text("Оплата")
            } footer: {
                Text(paid ? "Напомню за 10 минут до конца оплаты. Новый срок заменяет прежнее напоминание; когда машина поедет, напоминание отменится." : "")
            }
        }
        .navigationTitle("Парковка")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { paid = spot.paidUntil != nil }
        .onChange(of: paid) { _, on in
            if !on { spot.paidUntil = nil }
            if on, spot.paidUntil == nil { spot.paidUntil = Date().addingTimeInterval(3600) }
            ParkingReminders.reschedule(spot)
            try? context.save()
        }
        .onChange(of: spot.paidUntil) { _, _ in
            ParkingReminders.reschedule(spot)
            try? context.save()
        }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                guard let data = try? await item.loadTransferable(type: Data.self) else { return }
                await MainActor.run {
                    spot.photo = Self.compress(data)
                    try? context.save()
                }
            }
        }
        .onDisappear { try? context.save() }
    }

    /// Фото уменьшается до 1600 точек по большей стороне и сжимается — база не раздувается.
    private static func compress(_ data: Data) -> Data? {
        guard let image = UIImage(data: data) else { return nil }
        let side = max(image.size.width, image.size.height)
        let scale = min(1, 1600 / max(side, 1))
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let resized = UIGraphicsImageRenderer(size: size).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
        return resized.jpegData(compressionQuality: 0.6)
    }
}
