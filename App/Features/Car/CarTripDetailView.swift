import SwiftUI
import SwiftData
import MapKit
import Charts

/// Карточка поездки: маршрут, график скорости, цифры, правка пробега и заметка.
struct CarTripDetailView: View {
    @Bindable var trip: CarTrip
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @AppStorage(CarPrefs.fuelFactor) private var fuelFactor = 1.0
    @ObservedObject private var speeding = SpeedingStore.shared
    @State private var exportFile: ExportFile?

    private var correction: Double { fuelFactor > 0 ? fuelFactor : 1 }

    /// Качество данных поездки (D): сколько пути по адаптеру, сколько по GPS, где измерялся расход.
    @ViewBuilder
    private var qualitySection: some View {
        Section {
            if let coverage = TripQuality.coverage(trip.segments) {
                LabeledContent("По адаптеру", value: "\(Int((coverage.obd * 100).rounded())) %")
                LabeledContent("По GPS", value: "\(Int((coverage.gps * 100).rounded())) %")
                LabeledContent("Расход измерен", value: "на \(Int((coverage.fuel * 100).rounded())) % пути")
            } else {
                Text("Поездка записана до появления участков — источник пробега: \(trip.distanceObdKm > 0 ? "адаптер" : "GPS").")
                    .font(.footnote)
            }
            if trip.fuelPrice == nil, trip.fuelLiters != nil {
                Text("Цены топлива на день поездки нет — стоимость оценена по текущей цене.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Качество данных")
        }
    }

    var body: some View {
        let speeds = trip.speeds
        List {
            Section {
                TripReplayView(trip: trip)
                    .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                if trip.track.count >= 2 {
                    NavigationLink("Карта во весь экран") { TripReplayScreen(trip: trip) }
                }
            } footer: {
                if trip.gpsOnly {
                    Text("Поездка записана по GPS, без адаптера: обороты и расход не записывались.")
                }
            }

            Section("Поездка") {
                LabeledContent("Начало", value: trip.start.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("Конец", value: trip.end.formatted(date: .abbreviated, time: .shortened))
                if !trip.startPlace.isEmpty { LabeledContent("Откуда", value: trip.startPlace) }
                if !trip.endPlace.isEmpty { LabeledContent("Куда", value: trip.endPlace) }
                LabeledContent("Пробег", value: CarFormat.km(trip.distanceKm))
                LabeledContent("Длительность", value: CarFormat.duration(trip.duration))
                LabeledContent("Средняя скорость", value: "\(Int(trip.avgSpeed.rounded())) км/ч")
                if trip.maxSpeed > 0 {
                    LabeledContent("Максимальная скорость", value: "\(Int(trip.maxSpeed.rounded())) км/ч")
                }
            }

            if speeds.count >= 2 {
                Section("Скорость") {
                    Chart(speeds) { sample in
                        LineMark(x: .value("Минуты", sample.t / 60), y: .value("км/ч", sample.kmh))
                            .foregroundStyle(.red)
                    }
                    .chartXAxisLabel("мин")
                    .chartYAxisLabel("км/ч")
                    .frame(height: 160)
                }
            }

            Section {
                if trip.distanceObdKm > 0 {
                    LabeledContent("По адаптеру", value: CarFormat.km(trip.distanceObdKm))
                }
                if trip.distanceGpsKm > 0 {
                    LabeledContent("По GPS", value: CarFormat.km(trip.distanceGpsKm))
                }
                if let start = trip.odoStartKm {
                    LabeledContent("Одометр в начале", value: CarFormat.odometer(start))
                }
                if let end = trip.odoEndKm {
                    LabeledContent("Одометр в конце", value: CarFormat.odometer(end))
                }
                LabeledContent("Пробег вручную, км") {
                    TextField("не задан", value: $trip.distanceManualKm, format: .number)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 110)
                }
            } header: {
                Text("Пробег")
            } footer: {
                if trip.distanceMismatch {
                    Text("Адаптер и GPS расходятся больше чем на 5 %. В журнал идёт пробег по адаптеру; если он неверен, задайте пробег вручную.")
                } else {
                    Text("Пробег вручную заменяет расчётный. Чтобы вернуть расчётный, сотрите число.")
                }
            }

            if trip.fuelLiters != nil || trip.fuelLevelStart != nil || trip.coolantC != nil {
                Section {
                    if let liters = trip.fuel(factor: correction) {
                        LabeledContent("Топливо", value: CarFormat.liters(liters))
                    }
                    if let per100 = trip.fuelPer100(factor: correction) {
                        LabeledContent("Расход", value: "≈\(per100.short) л/100 км")
                    }
                    if let from = trip.fuelLevelStart, let to = trip.fuelLevelEnd {
                        LabeledContent("Уровень в баке", value: "\(Int(from.rounded())) % → \(Int(to.rounded())) %")
                    }
                    if let coolant = trip.coolantC {
                        LabeledContent("Охлаждающая жидкость", value: "\(Int(coolant.rounded())) °C")
                    }
                    if AppVariant.newInterface,
                       let cost = TripQuality.cost(fuelLiters: trip.fuelLiters, factor: correction, priceAtTrip: trip.fuelPrice,
                                                   currentPrice: UserDefaults.standard.double(forKey: CarPrefs.fuelPrice)) {
                        LabeledContent(cost.byCurrentPrice ? "Стоимость (по текущей цене)" : "Стоимость",
                                       value: "≈\(cost.value.short) zł")
                    }
                } header: {
                    Text("Топливо и двигатель")
                } footer: {
                    Text("Расход — оценка по датчику расхода воздуха, не замер. Уточняется по заправкам в настройках машины.")
                }
            }

            if AppVariant.newInterface {
                if trip.isVirtual {
                    Section {
                        Label("Поездка без записи: маршрут построен по дорогам, время и расход — оценка.",
                              systemImage: "point.topleft.down.to.point.bottomright.filled.curvepath")
                            .font(.footnote)
                    }
                } else {
                    qualitySection
                    SpeedingSection(uid: trip.uid, track: trip.track, start: trip.start, end: trip.end)
                }
            }

            Section("Заметка") {
                TextField("Куда и зачем", text: $trip.note, axis: .vertical)
            }

            Section {
                Button("Удалить поездку", role: .destructive) {
                    context.delete(trip)
                    dismiss()
                }
            }
        }
        .navigationTitle(trip.start.formatted(.dateTime.day().month(.wide)))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    exportFile = DetailedExport.make([trip], correction: correction).map(ExportFile.init)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Подробная выгрузка поездки")
            }
        }
        .sheet(item: $exportFile) { file in ShareSheet(items: [file.url]) }
    }
}

/// Превышения скорости в поездке: ограничения OpenStreetMap по треку и отметки Google во время навигации.
struct SpeedingSection: View {
    let uid: String
    let track: [TripPoint]
    let start: Date
    let end: Date
    @ObservedObject private var store = SpeedingStore.shared

    var body: some View {
        Section {
            if let stats = store.results[uid] {
                if stats.knownKm < 0.1 {
                    Text("На дорогах этой поездки ограничения в OpenStreetMap не указаны.")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    LabeledContent("С превышением") {
                        Text("\(SpeedingText.percent(stats.overShare)) пути · \(CarFormat.duration(stats.overSeconds))")
                            .foregroundStyle(SpeedingText.color(stats.overShare))
                    }
                    LabeledContent("Больше чем на 10 / 20 км/ч",
                                   value: "\(CarFormat.km(stats.over10Km)) / \(CarFormat.km(stats.over20Km))")
                    if stats.maxExcess > SpeedLimits.tolerance, let limit = stats.maxLimit {
                        LabeledContent("Наибольшее", value: "+\(Int(stats.maxExcess.rounded())) км/ч при \(Int(limit)) км/ч"
                                       + (stats.maxAtSecond.map { " · на \(CarFormat.duration($0))" } ?? ""))
                    }
                    Text("Ограничение известно на \(SpeedingText.percent(stats.coverage)) пути"
                         + (stats.implicitKm > 0.1 ? ", из них \(CarFormat.km(stats.implicitKm)) — по общему правилу" : "")
                         + ". Превышение меньше 5 км/ч не считается.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if store.busy.contains(uid) {
                HStack { ProgressView(); Text("Узнаю ограничения на дорогах…").foregroundStyle(.secondary) }
            } else if !PrivacySettings.isEnabled(.speedLimits) {
                Text("Выключено в «Авто → Конфиденциальность».").font(.footnote).foregroundStyle(.secondary)
            } else {
                Button("Посчитать превышения") { Task { await store.analyze(uid: uid, track: track) } }
                    .disabled(track.count < 2)
                if let problem = store.problem { Text(problem).font(.footnote).foregroundStyle(.orange) }
            }
            let marks = store.googleMarks(from: start, to: end)
            if !marks.isEmpty, let worst = marks.map(\.percent).max() {
                LabeledContent("Google в навигации", value: "\(marks.count) отметок, до +\(Int(worst.rounded())) %")
            }
        } header: {
            Text("Превышения скорости")
        } footer: {
            Text("Ограничения — из OpenStreetMap: они бывают неполными, временных знаков там нет. Это оценка манеры езды, не протокол.")
        }
        .task {
            if store.results[uid] == nil { await store.analyze(uid: uid, track: track) }
        }
    }
}

enum SpeedingText {
    static func percent(_ share: Double) -> String { "\(Int((share * 100).rounded())) %" }

    static func color(_ share: Double) -> Color {
        share > 0.2 ? .red : (share > 0.05 ? .orange : .primary)
    }
}
