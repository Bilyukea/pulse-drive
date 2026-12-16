import SwiftUI
import MapKit

/// Приборы: основные параметры движения в реальном времени, живая карта, ручная запись по GPS.
struct CarMonitorView: View {
    @ObservedObject private var service = CarTripService.shared
    @ObservedObject private var link = OBDLink.shared
    @State private var position: MapCameraPosition = .userLocation(followsHeading: false, fallback: .automatic)
    @State private var confirmStop = false

    /// Скорость: с адаптера, если он на связи, иначе GPS.
    private var speed: Double? { service.liveSpeed ?? service.liveGPSSpeed }
    private var speedSource: String {
        if service.liveSpeed != nil { return "адаптер" }
        if service.liveGPSSpeed != nil { return "GPS" }
        return "нет данных"
    }

    /// Мгновенный расход на 100 км; на малой скорости не показываем — цифра бессмысленна.
    private var per100: Double? {
        guard let rate = service.liveFuelRate, let speed, speed >= 10 else { return nil }
        return rate / speed * 100
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                statusBar
                speedBlock
                gaugesGrid
                mapBlock
                recordButton
            }
            .padding()
        }
        .navigationTitle("Приборы")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            service.startMonitoring()
            service.wake()
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            service.stopMonitoring()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .confirmationDialog("Закончить поездку?", isPresented: $confirmStop, titleVisibility: .visible) {
            Button("Закончить и сохранить") { service.stopTrip() }
        }
    }

    // MARK: - Блоки

    private var statusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(service.isRecording ? Color.red : (link.isReady ? Color.green : Color.gray))
                .frame(width: 10, height: 10)
            Text(link.bluetoothProblem ?? service.status).font(.subheadline)
            Spacer()
            if let accuracy = service.liveAccuracy {
                Label("±\(Int(accuracy.rounded())) м", systemImage: "location")
                    .font(.caption)
                    .foregroundStyle(accuracy <= 35 ? Color.secondary : Color.orange)
            }
        }
    }

    private var speedBlock: some View {
        VStack(spacing: 0) {
            Text(speed.map { "\(Int($0.rounded()))" } ?? "—")
                .font(.system(size: 88, weight: .bold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
            Text("км/ч · \(speedSource)").font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
    }

    private var gaugesGrid: some View {
        let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: columns, spacing: 10) {
            gauge(service.liveRPM.map { "\(Int($0.rounded()))" }, "об/мин")
            gauge(service.liveFuelRate.map { $0.formatted(.number.precision(.fractionLength(1))) }, "л/ч")
            gauge(per100.map { $0.formatted(.number.precision(.fractionLength(1))) }, "л/100 км")
            gauge(service.liveCoolant.map { "\(Int($0.rounded()))°" }, "двигатель")
            gauge(service.liveFuelLevel.map { "\(Int($0.rounded()))%" }, "бак")
            gauge(service.liveAltitude.map { "\(Int($0.rounded()))" }, "м высоты")
            if service.isRecording {
                gauge(service.liveDistanceKm.formatted(.number.precision(.fractionLength(1))), "км поездки")
                TimelineView(.periodic(from: .now, by: 1)) { timeline in
                    gauge(service.liveStart.map { formatClock(timeline.date.timeIntervalSince($0)) }, "в пути")
                }
                gauge(service.liveFuelLiters.map { $0.formatted(.number.precision(.fractionLength(1))) }, "л за поездку")
            }
        }
    }

    private func gauge(_ value: String?, _ unit: String) -> some View {
        VStack(spacing: 2) {
            Text(value ?? "—")
                .font(.title2.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Text(unit).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 10)
        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private var mapBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            TripMapView(segments: TrackSegment.build(service.liveTrack),
                        start: service.liveTrack.first.map(TrackSegment.coordinate),
                        showsUser: true,
                        position: $position)
                .frame(height: 300)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            SpeedLegend()
            if !service.isRecording {
                Text("Трек появится, когда начнётся запись поездки.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var recordButton: some View {
        if service.isRecording {
            Button(role: .destructive) {
                confirmStop = true
            } label: {
                Label(service.isManual ? "Остановить запись" : "Закончить поездку сейчас", systemImage: "stop.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        } else {
            VStack(spacing: 6) {
                Button {
                    service.startManualTrip()
                } label: {
                    Label("Начать запись по GPS", systemImage: "record.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                Text("Если адаптер на связи, поездка начнётся сама. Ручная запись — когда адаптер спит или не подключается: пишутся скорость и маршрут по GPS, заканчивается кнопкой.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
    }
}
