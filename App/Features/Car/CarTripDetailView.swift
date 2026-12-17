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
                qualitySection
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
    }
}
