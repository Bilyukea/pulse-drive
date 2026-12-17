#if LAB
import SwiftUI
import SwiftData
import Darwin

/// Экран разработчика Pulse Drive Lab: что за сборка, в каком режиме, что с источниками данных и хранилищем.
/// Есть только в Lab — в рабочую сборку этот файл не попадает.
@MainActor
struct LabDeveloperView: View {
    @Environment(\.modelContext) private var context
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @State private var pendingMode = AppVariant.selectedMode
    @State private var reportURL: URL?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            List {
                buildSection
                modeSection
                sourcesSection
                storageSection
                Section("Симулятор поездок") {
                    Label("Появится в Lab 0.2: воспроизведение записанных и синтетических поездок", systemImage: "play.circle")
                        .foregroundStyle(.secondary)
                }
                reportSection
            }
        }
        .navigationTitle("Lab")
    }

    // MARK: Разделы

    private var buildSection: some View {
        Section("Сборка") {
            row("Приложение", Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "—")
            row("Версия", AppVariant.version)
            row("Bundle ID", Bundle.main.bundleIdentifier ?? "—")
            row("Коммит", AppVariant.gitCommit)
        }
    }

    private var modeSection: some View {
        Section {
            Picker("Режим", selection: $pendingMode) {
                ForEach(AppVariant.LabMode.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .onChange(of: pendingMode) { _, mode in AppVariant.selectedMode = mode }
            row("Работает сейчас", AppVariant.mode.title)
            if pendingMode != AppVariant.mode {
                Label("Новый режим включится после перезапуска приложения (смахните его из списка открытых).",
                      systemImage: "arrow.clockwise")
                    .font(.footnote)
                    .foregroundStyle(.orange)
            }
        } header: {
            Text("Режим")
        } footer: {
            Text("«Демо»: адаптер, фоновый GPS, уведомления и маршруты Google выключены, данные — в отдельной базе. «Машина»: всё как в рабочей версии, но в своей базе Lab. Адаптер одновременно держит только одно приложение: перед тестом в машине выключите «Журнал пробегов» в рабочей Pulse Drive.")
        }
    }

    private var sourcesSection: some View {
        Section("Источники данных") {
            row("Адаптер", String(describing: link.state))
            row("Журнал", service.status)
            row("Параметры машины", service.supported.isEmpty ? "не запрошены" : "\(service.supported.count) PID")
            row("Циклов опроса", "\(service.pollCycles)")
            row("Последний цикл", service.lastPollDuration.map { "\(Int($0 * 1000)) мс" } ?? "—")
            row("С последнего ответа", service.lastPollAt.map { "\(Int(Date().timeIntervalSince($0))) с" } ?? "—")
            row("Геопозиция", service.locationAccess.isEmpty ? "—" : service.locationAccess)
            row("Точность GPS", service.liveAccuracy.map { "\(Int($0)) м" } ?? "—")
            row("Скорость GPS", service.liveGPSSpeed.map { "\(Int($0)) км/ч" } ?? "—")
            row("Идёт запись", service.isRecording ? (service.isManual ? "да, по GPS" : "да") : "нет")
        }
    }

    private var storageSection: some View {
        Section {
            row("База", MainStore.shared.mode.rawValue)
            row("Файл базы", AppVariant.storeURL?.lastPathComponent ?? "по умолчанию")
            row("Поездок", "\(count(CarTrip.self))")
            row("Мест", "\(count(SavedPlace.self))")
            row("Парковок", "\(count(ParkingSpot.self))")
            row("Черновик поездки", CarTripService.draftFileBytes.map { "\($0 / 1024) КБ" } ?? "нет")
            let queue = service.queueInfo
            row("Очередь записи", queue.count == 0 ? "пусто" : "\(queue.count) поездок, \(queue.bytes / 1024) КБ")
            if queue.unreadable > 0 { row("Нечитаемых в очереди", "\(queue.unreadable)") }
            if let problem = MainStore.shared.problem { row("Ошибка базы", problem) }
            if let problem = service.saveProblem { row("Запись поездок", problem) }
            row("Память", Self.memoryMB().map { String(format: "%.0f МБ", $0) } ?? "—")
        } header: {
            Text("Хранилище")
        } footer: {
            Text("Законченная поездка сначала ложится в очередь на диске и уходит из неё только после подтверждённой записи в базу (B1). Если база не открылась, поездки ждут в очереди, а не пропадают в памяти (B2).")
        }
    }

    private var reportSection: some View {
        Section {
            if let reportURL {
                ShareLink(item: reportURL) { Label("Отправить отчёт", systemImage: "square.and.arrow.up") }
            }
            Button {
                reportURL = makeReport()
            } label: {
                Label(reportURL == nil ? "Собрать диагностический отчёт" : "Собрать заново", systemImage: "doc.badge.gearshape")
            }
        } header: {
            Text("Отчёт")
        } footer: {
            Text("JSON без координат, VIN, ключей и идентификаторов устройства и адаптера.")
        }
    }

    // MARK: Помощники

    private func row(_ title: String, _ value: String) -> some View {
        LabeledContent(title) {
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }

    private func count<T: PersistentModel>(_ type: T.Type) -> Int {
        (try? context.fetchCount(FetchDescriptor<T>())) ?? 0
    }

    /// Сколько памяти занимает приложение (как считает iOS при выгрузке), МБ.
    static func memoryMB() -> Double? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        return Double(info.phys_footprint) / 1_048_576
    }

    /// В JSON пустое значение — null, а не Optional.
    private func nullable(_ value: Int?) -> Any { value.map { $0 as Any } ?? NSNull() }

    /// Обезличенный отчёт: только состояние приложения, без координат и идентификаторов.
    private func makeReport() -> URL? {
        let iso = ISO8601DateFormatter()
        let report: [String: Any] = [
            "created": iso.string(from: Date()),
            "app": Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "",
            "bundleId": Bundle.main.bundleIdentifier ?? "",
            "version": AppVariant.version,
            "commit": AppVariant.gitCommit,
            "mode": AppVariant.mode.rawValue,
            "iOS": ProcessInfo.processInfo.operatingSystemVersionString,
            "adapter": [
                "paired": OBDLink.savedAdapterID != nil,
                "state": String(describing: link.state),
                "supportedPIDs": service.supported.sorted(),
                "pollCycles": service.pollCycles,
                "lastPollMs": nullable(service.lastPollDuration.map { Int($0 * 1000) }),
            ],
            "journal": [
                "enabled": CarPrefs.isEnabled,
                "status": service.status,
                "recording": service.isRecording,
                "manual": service.isManual,
            ],
            "location": [
                "access": service.locationAccess,
                "accuracyM": nullable(service.liveAccuracy.map { Int($0) }),
            ],
            "storage": [
                "mode": MainStore.shared.mode.rawValue,
                "file": AppVariant.storeURL?.lastPathComponent ?? "default",
                "trips": count(CarTrip.self),
                "places": count(SavedPlace.self),
                "parkings": count(ParkingSpot.self),
                "draftBytes": nullable(CarTripService.draftFileBytes),
                "queueTrips": service.queueInfo.count,
                "queueUnreadable": service.queueInfo.unreadable,
                "queueBytes": service.queueInfo.bytes,
                "storeProblem": MainStore.shared.problem ?? NSNull(),
                "saveProblem": service.saveProblem ?? NSNull(),
            ],
            "memoryMB": nullable(Self.memoryMB().map { Int($0) }),
        ]
        guard JSONSerialization.isValidJSONObject(report),
              let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return nil }
        let stamp = Int(Date().timeIntervalSince1970)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pulse-drive-lab-report-\(stamp).json")
        return (try? data.write(to: url, options: .atomic)) != nil ? url : nil
    }
}

/// Метка на экране Lab: какая это сборка и в каком режиме.
struct LabBadge: View {
    var body: some View {
        Text(AppVariant.isDemo ? "LAB · ДЕМО" : "LAB")
            .font(.caption2.weight(.heavy))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill(AppVariant.isDemo ? Color.orange : Color.purple))
            .foregroundStyle(.white)
            .accessibilityLabel(AppVariant.isDemo ? "Лаборатория, демо-режим" : "Лаборатория")
    }
}
#endif
