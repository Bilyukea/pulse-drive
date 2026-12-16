import SwiftUI
import MapKit

/// Цвет трека по скорости.
enum SpeedColor {
    static func color(_ kmh: Double) -> Color {
        switch kmh {
        case ..<20: return .blue
        case ..<50: return .green
        case ..<90: return .yellow
        case ..<120: return .orange
        default: return .red
        }
    }

    static let legend: [(String, Color)] = [
        ("<20", .blue), ("20–50", .green), ("50–90", .yellow), ("90–120", .orange), (">120", .red),
    ]
}

/// Отрезок трека одного цвета.
struct TrackSegment: Identifiable {
    let id: Int
    let coordinates: [CLLocationCoordinate2D]
    let color: Color

    /// Режет очищенный трек на отрезки по цвету скорости.
    static func build(_ track: [TripPoint]) -> [TrackSegment] {
        guard track.count >= 2 else { return [] }
        var segments: [TrackSegment] = []
        var current: [CLLocationCoordinate2D] = [coordinate(track[0])]
        var currentColor = SpeedColor.color(TrackCleaner.speed(from: track[0], to: track[1]))
        for index in 1..<track.count {
            let color = SpeedColor.color(TrackCleaner.speed(from: track[index - 1], to: track[index]))
            if color != currentColor, current.count >= 2 {
                segments.append(TrackSegment(id: segments.count, coordinates: current, color: currentColor))
                // Новый отрезок начинается с конца предыдущего — линия без разрывов.
                current = [current[current.count - 1]]
            }
            currentColor = color
            current.append(coordinate(track[index]))
        }
        if current.count >= 2 {
            segments.append(TrackSegment(id: segments.count, coordinates: current, color: currentColor))
        }
        return segments
    }

    static func coordinate(_ point: TripPoint) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: point.lat, longitude: point.lon)
    }
}

/// Карта поездки: трек по цвету скорости, старт и финиш, необязательный маркер «машина здесь».
struct TripMapView: View {
    let segments: [TrackSegment]
    var start: CLLocationCoordinate2D?
    var finish: CLLocationCoordinate2D?
    var marker: CLLocationCoordinate2D?
    /// Показывать своё положение (для живой карты).
    var showsUser = false
    @Binding var position: MapCameraPosition

    var body: some View {
        Map(position: $position) {
            ForEach(segments) { segment in
                MapPolyline(coordinates: segment.coordinates)
                    .stroke(segment.color, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round))
            }
            if let start {
                Marker("Старт", systemImage: "flag", coordinate: start).tint(.green)
            }
            if let finish {
                Marker("Финиш", systemImage: "flag.checkered", coordinate: finish).tint(.red)
            }
            if let marker {
                Annotation("", coordinate: marker, anchor: .center) {
                    Image(systemName: "car.circle.fill")
                        .font(.title)
                        .foregroundStyle(.white, .black)
                        .shadow(radius: 2)
                }
            }
            if showsUser { UserAnnotation() }
        }
        .mapControls {
            MapCompass()
            MapScaleView()
            if showsUser { MapUserLocationButton() }
        }
    }
}

/// Легенда цветов скорости.
struct SpeedLegend: View {
    var body: some View {
        HStack(spacing: 8) {
            ForEach(Array(SpeedColor.legend.enumerated()), id: \.offset) { _, item in
                HStack(spacing: 3) {
                    Capsule().fill(item.1).frame(width: 14, height: 5)
                    Text(item.0).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Text("км/ч").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Разбор поездки на карте: ползунок по времени двигает машину по треку и показывает параметры в этот момент.
struct TripReplayView: View {
    let trip: CarTrip
    /// Во весь экран — карта выше.
    var fullScreen = false

    @State private var track: [TripPoint] = []
    @State private var segments: [TrackSegment] = []
    @State private var samples: [TripSample] = []
    @State private var position: MapCameraPosition = .automatic
    @State private var t: Double = 0
    @State private var scrubbing = false

    private var duration: Double { max(1, trip.duration) }

    var body: some View {
        VStack(spacing: 10) {
            TripMapView(segments: segments,
                        start: track.first.map(TrackSegment.coordinate),
                        finish: track.last.map(TrackSegment.coordinate),
                        marker: scrubbing || t > 0 ? markerCoordinate : nil,
                        position: $position)
                .frame(height: fullScreen ? 420 : 260)
                .clipShape(RoundedRectangle(cornerRadius: 12))
            SpeedLegend()
            if track.count >= 2 {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(trip.start.addingTimeInterval(t).formatted(date: .omitted, time: .standard))
                            .font(.subheadline.monospacedDigit().weight(.semibold))
                        Spacer()
                        Text("\(CarFormat.duration(t)) из \(CarFormat.duration(duration))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Slider(value: $t, in: 0...duration, onEditingChanged: { editing in scrubbing = editing })
                    valuesRow
                }
            } else {
                Text("Маршрут не записан — не было доступа к геопозиции.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .task(id: trip.uid) { load() }
    }

    private var markerCoordinate: CLLocationCoordinate2D? {
        TrackCleaner.position(at: t, in: track).map { CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon) }
    }

    /// Отсчёт журнала, ближайший к моменту на ползунке.
    private var sample: TripSample? {
        guard !samples.isEmpty else { return nil }
        var low = 0, high = samples.count - 1
        while high - low > 1 {
            let mid = (low + high) / 2
            if samples[mid].t <= t { low = mid } else { high = mid }
        }
        return abs(samples[low].t - t) <= abs(samples[high].t - t) ? samples[low] : samples[high]
    }

    /// Скорость по треку, если журнала параметров нет (поездки до версии 0.8.1).
    private var trackSpeed: Double? {
        guard track.count >= 2 else { return nil }
        guard let index = track.firstIndex(where: { $0.t >= t }), index > 0 else { return nil }
        return TrackCleaner.speed(from: track[index - 1], to: track[index])
    }

    @ViewBuilder
    private var valuesRow: some View {
        let current = sample
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            value((current?.kmh ?? trackSpeed).map { "\(Int($0.rounded()))" } ?? "—", "км/ч")
            value(current?.rpm.map { "\(Int($0.rounded()))" } ?? "—", "об/мин")
            value(current?.lph.map { $0.formatted(.number.precision(.fractionLength(1))) } ?? "—", "л/ч")
            value(current?.alt.map { "\(Int($0.rounded()))" } ?? "—", "м высоты")
        }
    }

    private func value(_ text: String, _ unit: String) -> some View {
        VStack(spacing: 0) {
            Text(text).font(.title3.weight(.bold).monospacedDigit())
            Text(unit).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private func load() {
        track = trip.cleanTrack
        segments = TrackSegment.build(track)
        samples = trip.samples
        t = 0
    }
}

/// Разбор поездки во весь экран.
struct TripReplayScreen: View {
    let trip: CarTrip

    var body: some View {
        ScrollView {
            TripReplayView(trip: trip, fullScreen: true)
                .padding()
        }
        .navigationTitle(trip.start.formatted(.dateTime.day().month(.wide).hour().minute()))
        .navigationBarTitleDisplayMode(.inline)
    }
}
