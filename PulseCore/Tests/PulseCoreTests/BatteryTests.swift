import Foundation
import XCTest
@testable import PulseCore

/// Аккумулятор: заряд по напряжению покоя, провал при пуске, зарядка, разряд на стоянке, опрос на стоянке.
final class BatteryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testStateOfCharge() {
        XCTAssertEqual(BatteryMath.stateOfCharge(restVolts: 12.8), 100)
        XCTAssertEqual(BatteryMath.stateOfCharge(restVolts: 11.5), 0)
        XCTAssertEqual(BatteryMath.stateOfCharge(restVolts: 12.24), 50, accuracy: 0.001)
        XCTAssertEqual(BatteryMath.stateOfCharge(restVolts: 12.345), 62.5, accuracy: 0.01)
        XCTAssertEqual(BatteryMath.restVerdict(volts: 12.6), .good)
        XCTAssertEqual(BatteryMath.restVerdict(volts: 12.35), .attention)
        XCTAssertEqual(BatteryMath.restVerdict(volts: 12.1), .bad)
    }

    func testCrankLimitDependsOnTemperature() {
        XCTAssertEqual(BatteryMath.crankLimit(temperature: nil), 9.6)
        XCTAssertEqual(BatteryMath.crankLimit(temperature: 30), 9.6)
        XCTAssertEqual(BatteryMath.crankLimit(temperature: -25), 8.5)
        XCTAssertEqual(BatteryMath.crankLimit(temperature: 7), 9.35, accuracy: 0.001)
        XCTAssertEqual(BatteryMath.crankVerdict(minVolts: 10.4, temperature: 20), .good)
        XCTAssertEqual(BatteryMath.crankVerdict(minVolts: 9.8, temperature: 20), .attention)
        XCTAssertEqual(BatteryMath.crankVerdict(minVolts: 9.3, temperature: 20), .bad)
        // На морозе тот же провал ещё нормален.
        XCTAssertEqual(BatteryMath.crankVerdict(minVolts: 9.3, temperature: -15), .good)
        XCTAssertEqual(BatteryMath.chargeVerdict(volts: 14.2), .good)
        XCTAssertEqual(BatteryMath.chargeVerdict(volts: 13.4), .attention)
        XCTAssertEqual(BatteryMath.chargeVerdict(volts: 12.9), .bad)
        XCTAssertEqual(BatteryMath.drainVerdict(milliamps: 30), .good)
        XCTAssertEqual(BatteryMath.drainVerdict(milliamps: 80), .attention)
        XCTAssertEqual(BatteryMath.drainVerdict(milliamps: 250), .bad)
    }

    /// Стоянка 3 часа → покой; зажигание → частые замеры; стартер → провал; генератор → завёлся; температура.
    func testRestThenCrankThenStart() {
        var watch = BatteryWatch(stoppedAt: t0.addingTimeInterval(-3 * 3600))
        var events: [BatteryEvent] = []
        func feed(_ seconds: Double, _ volts: Double) { events += watch.sample(volts, at: t0.addingTimeInterval(seconds)) }
        for second in 0..<15 { feed(Double(second), 12.6) }
        XCTAssertNil(watch.burstUntil)
        feed(15, 12.3)                       // зажигание
        XCTAssertNotNil(watch.burstUntil)
        XCTAssertEqual(ParkedPoll.voltageInterval(now: t0.addingTimeInterval(15.1), burstUntil: watch.burstUntil), 0.05)
        feed(15.5, 12.3)
        feed(16, 10.2)                       // стартер
        feed(16.05, 10.0)
        feed(16.1, 10.1)
        feed(16.15, 10.3)
        feed(16.6, 12.4)                     // провал кончился
        XCTAssertTrue(events.filter { $0.kind == .crank }.isEmpty, "ждём, заведётся ли")
        feed(17, 13.9)
        feed(17.5, 14.1)                     // генератор
        XCTAssertTrue(watch.running)
        XCTAssertTrue(events.filter { $0.kind == .crank }.isEmpty, "ждём температуру")
        events += watch.coolant(8, at: t0.addingTimeInterval(19))

        let rests = events.filter { $0.kind == .rest }
        XCTAssertEqual(rests.count, 1)
        XCTAssertEqual(rests.first?.volts, 12.6)
        XCTAssertEqual(rests.first?.hoursParked ?? 0, 3, accuracy: 0.01)
        let cranks = events.filter { $0.kind == .crank }
        XCTAssertEqual(cranks.count, 1)
        let crank = cranks[0]
        XCTAssertEqual(crank.volts, 12.6)
        XCTAssertEqual(crank.minVolts, 10.0)
        XCTAssertEqual(crank.started, true)
        XCTAssertEqual(crank.temperature, 8)
        XCTAssertEqual(crank.samples, 5)
    }

    func testCrankWithoutStartIsRecordedAsAttempt() {
        var watch = BatteryWatch(stoppedAt: t0.addingTimeInterval(-600))
        var events: [BatteryEvent] = []
        func feed(_ seconds: Double, _ volts: Double) { events += watch.sample(volts, at: t0.addingTimeInterval(seconds)) }
        for second in 0..<10 { feed(Double(second), 12.5) }
        feed(10, 9.9)
        feed(10.1, 9.7)
        feed(10.2, 9.8)
        feed(10.6, 12.3)
        for second in 11..<40 { feed(Double(second), 12.4) }
        let cranks = events.filter { $0.kind == .crank }
        XCTAssertEqual(cranks.count, 1)
        XCTAssertEqual(cranks.first?.started, false)
        XCTAssertEqual(cranks.first?.minVolts, 9.7)
        XCTAssertTrue(events.filter { $0.kind == .rest }.isEmpty, "стоянка короче двух часов")
        XCTAssertFalse(watch.running)
    }

    func testChargeVoltageAfterStart() {
        var watch = BatteryWatch()
        var events = watch.engine(running: true, at: t0)
        for second in stride(from: 0, through: 700, by: 10) {
            events += watch.sample(second < 300 ? 14.4 : 14.0, at: t0.addingTimeInterval(Double(second)))
        }
        let charges = events.filter { $0.kind == .charge }
        XCTAssertEqual(charges.count, 1)
        XCTAssertEqual(charges.first?.volts ?? 0, 14.0, accuracy: 0.001)
    }

    func testStopIgnoredWhileAlternatorCharges() {
        var watch = BatteryWatch()
        _ = watch.sample(14.0, at: t0)
        _ = watch.engine(running: true, at: t0)
        _ = watch.engine(running: false, at: t0.addingTimeInterval(5))
        XCTAssertTrue(watch.running)
        _ = watch.sample(12.5, at: t0.addingTimeInterval(30))
        _ = watch.engine(running: false, at: t0.addingTimeInterval(31))
        XCTAssertFalse(watch.running)
        XCTAssertEqual(watch.stoppedAt, t0.addingTimeInterval(31))
    }

    func testParkedPollRarelyTouchesBus() {
        XCTAssertEqual(ParkedPoll.voltageInterval(now: t0, burstUntil: nil), 1)
        XCTAssertEqual(ParkedPoll.probeInterval(now: t0, stoppedAt: nil, ignitionOn: true), 2)
        XCTAssertEqual(ParkedPoll.probeInterval(now: t0, stoppedAt: t0.addingTimeInterval(-60), ignitionOn: false), 20)
        XCTAssertEqual(ParkedPoll.probeInterval(now: t0, stoppedAt: t0.addingTimeInterval(-3600), ignitionOn: false), 60)
    }

    private func crank(day: Int, drop: Double, temperature: Double = 5) -> BatteryEvent {
        BatteryEvent(kind: .crank, date: t0.addingTimeInterval(Double(day) * 86400), volts: 12.6,
                     minVolts: 12.6 - drop, started: true, temperature: temperature, samples: 6)
    }

    func testCrankTrendComparesSameTemperatureBand() {
        var events = (0..<4).map { crank(day: $0, drop: 2.0) } + (10..<14).map { crank(day: $0, drop: 2.5) }
        // Пуски в другом диапазоне температур и неудачные попытки в сравнение не входят.
        events.append(crank(day: 20, drop: 4, temperature: 30))
        var failed = crank(day: 21, drop: 5)
        failed.started = false
        events.append(failed)
        let trend = BatteryAnalysis.crankTrend(events)
        XCTAssertEqual(trend?.band, "0…10 °C")
        XCTAssertEqual(trend?.count, 8)
        XCTAssertEqual(trend?.change ?? 0, 0.25, accuracy: 0.0001)
        XCTAssertNil(BatteryAnalysis.crankTrend(Array(events.prefix(5))))
        XCTAssertEqual(BatteryAnalysis.cranksNeeded(Array(events.prefix(5))), 3)
    }

    func testParkingDrain() {
        // Ночь у дома: замеры каждый час с 2-го по 14-й, напряжение медленно падает.
        let night = (2...14).map { hour -> BatteryEvent in
            BatteryEvent(kind: .rest, date: t0.addingTimeInterval(Double(hour) * 3600),
                         volts: 12.62 - 0.004 * Double(hour - 2), hoursParked: Double(hour))
        }
        let drain = BatteryAnalysis.drain(night, capacity: 45)
        XCTAssertNotNil(drain)
        XCTAssertEqual(drain?.hours ?? 0, 10, accuracy: 0.001)
        XCTAssertEqual(drain?.percentPerDay ?? 0, 12, accuracy: 0.01)
        XCTAssertEqual(drain?.ampHoursPerDay ?? 0, 5.4, accuracy: 0.01)
        XCTAssertEqual(drain?.milliamps ?? 0, 225, accuracy: 0.5)
        XCTAssertNil(BatteryAnalysis.drain(night, capacity: nil)?.ampHoursPerDay)

        // Короткая стоянка (охват меньше 6 часов) не годится; берётся последняя подходящая.
        let short = (2...7).map { hour -> BatteryEvent in
            BatteryEvent(kind: .rest, date: t0.addingTimeInterval(86400 + Double(hour) * 3600),
                         volts: 12.5, hoursParked: Double(hour))
        }
        XCTAssertEqual(BatteryAnalysis.drain(night + short, capacity: 45)?.start, night[2].date)
        XCTAssertNil(BatteryAnalysis.drain(short, capacity: 45))
    }

    func testEventsRoundTrip() throws {
        let event = crank(day: 1, drop: 2.2)
        let data = try JSONEncoder().encode([event])
        XCTAssertEqual(try JSONDecoder().decode([BatteryEvent].self, from: data), [event])
    }
}
