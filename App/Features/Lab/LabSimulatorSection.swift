#if LAB
import SwiftUI

/// Экран Lab: симулятор поездок и запись сырых данных.
///
/// Симулятор прогоняет готовый сценарий через тот же движок поездки, что работает в машине, и показывает,
/// что получилось. В демо-режиме результат можно записать в демо-журнал — обычным путём через очередь.
/// Запись сырых данных сохраняет события адаптера и GPS в файл на телефоне; его можно прогнать через движок.
@MainActor
struct LabSimulatorSection: View {
    @ObservedObject private var service = CarTripService.shared
    @State private var scenario = TripSimulator.Scenario.adapterDropout
    @State private var lastRun: TripSimulator?
    @State private var replayLines: [String] = []
    @State private var rawFile: ExportFile?

    var body: some View {
        Section {
            Picker("Сценарий", selection: $scenario) {
                ForEach(TripSimulator.Scenario.allCases) { Text($0.title).tag($0) }
            }
            Text("Ожидается: \(scenario.expectation)")
                .font(.footnote)
                .foregroundStyle(.secondary)
            Button {
                lastRun = TripSimulator.run(scenario)
            } label: {
                Label("Прогнать сценарий", systemImage: "play.circle")
            }
            if let lastRun {
                ForEach(Array(Self.describe(lastRun.finished, fuelTaken: lastRun.fuelTaken).enumerated()), id: \.offset) {
                    Text($0.element).font(.footnote.monospacedDigit())
                }
                if AppVariant.isDemo, !lastRun.finished.isEmpty {
                    Button {
                        service.storeSimulatedTrips(lastRun.finished)
                    } label: {
                        Label("Записать в демо-журнал", systemImage: "tray.and.arrow.down")
                    }
                }
            }
        } header: {
            Text("Симулятор поездок")
        } footer: {
            Text("Координаты сценариев — условная сетка у точки 0°, 0°, не реальные места. Запись в журнал — только в демо-режиме и через ту же очередь, что у настоящих поездок.")
        }

        Section {
            Toggle("Записывать сырые данные", isOn: Binding(
                get: { service.rawRecorder?.isRecording ?? false },
                set: { service.setRawRecording($0) }))
            if let recorder = service.rawRecorder {
                LabeledContent("Событий в записи", value: "\(recorder.eventCount)")
                LabeledContent("Файл", value: "\(recorder.bytes / 1024) КБ")
                if recorder.bytes > 0, !recorder.isRecording {
                    Button {
                        replayLines = Self.replay(recorder.url)
                    } label: {
                        Label("Прогнать запись через движок", systemImage: "arrow.triangle.2.circlepath")
                    }
                    Button {
                        rawFile = ExportFile(url: recorder.url)
                    } label: {
                        Label("Поделиться файлом записи", systemImage: "square.and.arrow.up")
                    }
                }
            }
            ForEach(Array(replayLines.enumerated()), id: \.offset) {
                Text($0.element).font(.footnote.monospacedDigit())
            }
        } header: {
            Text("Сырые данные поездки")
        } footer: {
            Text("Пишутся ответы адаптера, точки GPS и нажатия «Начать / Закончить». Файл с координатами остаётся на телефоне и никуда не отправляется сам — только кнопкой «Поделиться». В GitHub его не кладём.")
        }
        .sheet(item: $rawFile) { file in ShareSheet(items: [file.url]) }
    }

    /// Итог прогона: по строке на поездку и строка о топливе.
    static func describe(_ finished: [TripSimulator.Finished], fuelTaken: Double) -> [String] {
        guard !finished.isEmpty else { return ["Поездок нет"] }
        var lines = finished.enumerated().map { index, trip -> String in
            let segments = trip.draft.segments ?? []
            let gpsKm = TripSegments.km(segments.filter { $0.source == .gps })
            let minutes = Int(trip.draft.lastAlive.timeIntervalSince(trip.draft.start) / 60)
            return String(format: "№%d: %.2f км (GPS %.2f), %d мин, %@", index + 1, trip.draft.distanceKm, gpsKm,
                          minutes, reasonTitle(trip.reason))
        }
        let burned = finished.reduce(0) { $0 + ($1.draft.hasFuel ? $1.draft.fuelLiters : 0) }
        lines.append(String(format: "Топливо: израсходовано %.3f л, списано из бака %.3f л", burned, fuelTaken))
        return lines
    }

    static func reasonTitle(_ reason: TripEndReason) -> String {
        switch reason {
        case .engineOff: return "двигатель заглушён"
        case .adapterSilent: return "адаптер молчит"
        case .manualStop: return "кнопка «Закончить»"
        case .recovered: return "закрыта после перезапуска"
        }
    }

    /// Прогнать файл сырых данных через движок с текущим временем ожидания.
    static func replay(_ url: URL) -> [String] {
        do {
            let log = try RawTripLog.read(url)
            let config = TripEngine.Config(stopTimeout: CarPrefs.stopTimeoutSeconds)
            let result = TripReplay.run(log.events, startedAt: log.header.startedAt, config: config,
                                        fuelCorrection: CarPrefs.fuelCorrection)
            var lines = ["Событий: \(log.events.count)"] + describe(result.finished, fuelTaken: result.fuelTaken)
            if let open = result.open {
                lines.append(String(format: "Не закончена к концу записи: %.2f км", open.distanceKm))
            }
            return lines
        } catch {
            return ["Запись не читается: \(error.localizedDescription)"]
        }
    }
}
#endif
