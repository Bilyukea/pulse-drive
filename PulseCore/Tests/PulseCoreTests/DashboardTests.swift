import Foundation
import XCTest
@testable import PulseCore

/// Этап C: свежесть показаний, состояние вкладки «Поездка», профили приборов, сворачивание у манёвра,
/// приоритет звука, голосовые команды приборов.
final class DashboardTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func snapshot(speedAge: Double? = nil, coolantAge: Double? = nil, linkUp: Bool = true,
                          gps: (kmh: Double, age: Double)? = nil) -> LiveSnapshot {
        var s = LiveSnapshot()
        s.linkUp = linkUp
        if let speedAge {
            s.values[.speed] = 0
            s.stamps[.speed] = now.addingTimeInterval(-speedAge)
            s.values[.rpm] = 800
            s.stamps[.rpm] = now.addingTimeInterval(-speedAge)
        }
        if let coolantAge {
            s.values[.coolant] = 88
            s.stamps[.coolant] = now.addingTimeInterval(-coolantAge)
        }
        if let gps {
            s.gpsSpeedKmh = gps.kmh
            s.gpsAt = now.addingTimeInterval(-gps.age)
        }
        return s
    }

    // MARK: Свежесть

    func testSpeedIsFreshForFiveSeconds() {
        XCTAssertEqual(SpeedReading.resolve(snapshot(speedAge: 4), now: now), SpeedReading(kmh: 0, source: .adapter),
                       "настоящий ноль с адаптера показывается")
        XCTAssertNil(SpeedReading.resolve(snapshot(speedAge: 6), now: now), "старая скорость — не ноль, а «нет данных»")
    }

    func testCoolantIsFreshForAMinute() {
        XCTAssertEqual(snapshot(coolantAge: 59).fresh(.coolant, now: now), 88)
        XCTAssertNil(snapshot(coolantAge: 61).fresh(.coolant, now: now))
    }

    func testLinkLossDropsFreshnessImmediately() {
        XCTAssertNil(snapshot(speedAge: 1, coolantAge: 1, linkUp: false).fresh(.coolant, now: now))
        XCTAssertNil(SpeedReading.resolve(snapshot(speedAge: 1, linkUp: false), now: now))
    }

    func testGpsSpeedWhenAdapterSilent() {
        let reading = SpeedReading.resolve(snapshot(speedAge: 30, gps: (52, 1)), now: now)
        XCTAssertEqual(reading, SpeedReading(kmh: 52, source: .gps))
    }

    func testDataStatus() {
        XCTAssertEqual(DataStatus.resolve(snapshot: snapshot(linkUp: false), recording: false, now: now), .noData)
        XCTAssertEqual(DataStatus.resolve(snapshot: snapshot(), recording: false, now: now), .adapterConnected)
        XCTAssertEqual(DataStatus.resolve(snapshot: snapshot(speedAge: 1), recording: false, now: now), .engineData)
        XCTAssertEqual(DataStatus.resolve(snapshot: snapshot(speedAge: 1), recording: true, now: now), .recordingOBD)
        XCTAssertEqual(DataStatus.resolve(snapshot: snapshot(speedAge: 20), recording: true, now: now), .recordingGPS)
    }

    // MARK: Вкладка «Поездка»

    func testTripScreenStates() {
        XCTAssertEqual(TripScreen.resolve(navigationActive: false, recording: false, moving: false, summaryPending: false), .parked)
        XCTAssertEqual(TripScreen.resolve(navigationActive: false, recording: true, moving: false, summaryPending: false), .driving)
        XCTAssertEqual(TripScreen.resolve(navigationActive: false, recording: false, moving: true, summaryPending: true), .driving)
        XCTAssertEqual(TripScreen.resolve(navigationActive: true, recording: false, moving: false, summaryPending: true), .navigation,
                       "навигация не зависит от записи")
        XCTAssertEqual(TripScreen.resolve(navigationActive: false, recording: false, moving: false, summaryPending: true), .summary)
    }

    // MARK: Профили приборов

    func testProfilesShowAnyNumberAndHideMissing() {
        let all = Set(DashGauge.allCases)
        XCTAssertEqual(GaugeProfile.city.visible(custom: [], available: all), [.instant, .average, .coolant])
        XCTAssertEqual(GaugeProfile.minimum.visible(custom: [], available: all), [])
        XCTAssertEqual(GaugeProfile.custom.visible(custom: [.voltage, .rpm, .load, .cost], available: all), [.voltage, .rpm, .load, .cost])
        // У каждого профиля свой набор любой длины; без сохранённого — набор по умолчанию.
        XCTAssertEqual(GaugeProfile.city.visible(stored: DashGauge.allCases, available: all), DashGauge.allCases)
        XCTAssertEqual(GaugeProfile.minimum.visible(stored: [.rpm, .coolant], available: all), [.rpm, .coolant])
        XCTAssertEqual(GaugeProfile.highway.visible(stored: nil, available: all), [.average, .remaining, .cost])
        // Остаток в баке не введён — виджет скрыт, а не «бак?».
        XCTAssertEqual(GaugeProfile.highway.visible(custom: [], available: all.subtracting([.remaining])), [.average, .cost])
    }

    func testCustomOrderIsKept() {
        let stored = GaugeProfile.storeCustom([.coolant, .rpm, .instant])
        XCTAssertEqual(GaugeProfile.parseCustom(stored), [.coolant, .rpm, .instant])
        XCTAssertEqual(GaugeProfile.parseCustom("rpm,rpm,bogus,load"), [.rpm, .load])
    }

    // MARK: Сворачивание у манёвра

    func testCollapsesNearManeuverWithoutFlicker() {
        var collapse = ManeuverCollapse()
        XCTAssertFalse(collapse.update(stepID: "a", meters: 900, speedKmh: 50))
        XCTAssertTrue(collapse.update(stepID: "a", meters: 240, speedKmh: 50))
        // Дрожание GPS около границы — не мигает.
        XCTAssertTrue(collapse.update(stepID: "a", meters: 260, speedKmh: 50))
        XCTAssertTrue(collapse.update(stepID: "a", meters: 245, speedKmh: 50))
        XCTAssertTrue(collapse.update(stepID: "a", meters: 380, speedKmh: 50))
        // Манёвр пройден, следующий далеко — показатели возвращаются.
        XCTAssertFalse(collapse.update(stepID: "b", meters: 2000, speedKmh: 50))
    }

    func testCollapsesByTimeOnHighway() {
        var collapse = ManeuverCollapse()
        // 120 км/ч ≈ 33 м/с: 450 м — около 13,5 с.
        XCTAssertTrue(collapse.update(stepID: "exit", meters: 450, speedKmh: 120))
    }

    func testStaysCollapsedWhenNextManeuverIsClose() {
        var collapse = ManeuverCollapse()
        XCTAssertTrue(collapse.update(stepID: "a", meters: 100, speedKmh: 30))
        XCTAssertTrue(collapse.update(stepID: "b", meters: 150, speedKmh: 30), "сразу следующий поворот — не разворачиваем")
        XCTAssertFalse(collapse.update(stepID: "c", meters: 300, speedKmh: 30))
    }

    func testNoRouteMeansExpanded() {
        var collapse = ManeuverCollapse()
        XCTAssertTrue(collapse.update(stepID: "a", meters: 100, speedKmh: 30))
        XCTAssertFalse(collapse.update(stepID: nil, meters: nil, speedKmh: 30))
    }

    // MARK: Приоритет звука

    func testHigherPriorityPausesLowerAndResumesIt() {
        var audio = AudioArbiter()
        XCTAssertEqual(audio.began(.media), [])
        XCTAssertEqual(audio.began(.guide), [.pause(.media)])
        XCTAssertEqual(audio.began(.navigation), [.pause(.guide)])
        XCTAssertFalse(audio.mayStart(.voice))
        XCTAssertEqual(audio.ended(.navigation), [.resume(.guide)])
        XCTAssertEqual(audio.ended(.guide), [.resume(.media)])
    }

    func testManualPauseIsNotResumed() {
        var audio = AudioArbiter()
        _ = audio.began(.media)
        audio.pausedByOwner(.media)
        _ = audio.began(.voice)
        XCTAssertEqual(audio.ended(.voice), [], "владелец поставил видео на паузу — не включаем")
    }

    func testStoppedSourceIsForgotten() {
        var audio = AudioArbiter()
        _ = audio.began(.media)
        _ = audio.began(.guide)
        XCTAssertEqual(audio.stopped(.media), [], "видео закрыто — не возвращается")
        XCTAssertEqual(audio.ended(.guide), [])
    }

    func testCallInterruptionResumesOnlyWhatPlayed() {
        var audio = AudioArbiter()
        _ = audio.began(.media)
        XCTAssertEqual(audio.interruptionBegan(), [.pause(.media)])
        XCTAssertFalse(audio.mayStart(.guide))
        XCTAssertEqual(audio.interruptionEnded(), [.resume(.media)])

        var quiet = AudioArbiter()
        _ = quiet.interruptionBegan()
        XCTAssertEqual(quiet.interruptionEnded(), [], "ничего не играло — ничего не включаем")
    }

    // MARK: Голосовые команды приборов

    func testDashboardVoiceCommands() {
        XCTAssertEqual(DashboardIntent.parse("Скрой приборы"), .hideGauges)
        XCTAssertEqual(DashboardIntent.parse("покажи расход"), .showFuel)
        XCTAssertEqual(DashboardIntent.parse("Только скорость"), .speedOnly)
        XCTAssertEqual(DashboardIntent.parse("верни приборы"), .showGauges)
        XCTAssertEqual(DashboardIntent.parse("режим трасса"), .profile(.highway))
        XCTAssertNil(DashboardIntent.parse("поехали домой"))
        XCTAssertNil(DashboardIntent.parse("включи на ютубе приборы для авто"), "не перехватываем чужие команды")
    }
}

final class TripSummaryTests: XCTestCase {
    func testSummaryFromRecord() throws {
        let sim = TripSimulator.run(.city)
        let draft = try XCTUnwrap(sim.finished.first).draft
        let record = TripRecord(draft: draft, uid: "x", odoEnd: nil)
        let summary = TripSummary(record: record, reason: .engineOff, fuelFactor: 1.1, fuelPrice: 6.5, save: .saving)
        XCTAssertEqual(summary.km, 15, accuracy: 0.2)
        let liters = try XCTUnwrap(summary.fuelLiters)
        XCTAssertEqual(liters, draft.fuelLiters * 1.1, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(summary.cost), liters * 6.5, accuracy: 1e-9)
        XCTAssertNotNil(summary.parking)
        XCTAssertTrue(summary.isPending(now: summary.end.addingTimeInterval(600), dismissedID: nil))
        XCTAssertFalse(summary.isPending(now: summary.end.addingTimeInterval(600), dismissedID: "x"))
        XCTAssertFalse(summary.isPending(now: summary.end.addingTimeInterval(3 * 3600), dismissedID: nil))
    }

    func testNoPriceNoCost() throws {
        let record = TripRecord(draft: try XCTUnwrap(TripSimulator.run(.manualGPS).finished.first).draft, uid: "y", odoEnd: nil)
        let summary = TripSummary(record: record, reason: .manualStop, fuelFactor: 1, fuelPrice: 0, save: .saved)
        XCTAssertNil(summary.fuelLiters, "по GPS расход не измерялся")
        XCTAssertNil(summary.cost)
    }
}

final class NavigatorMapTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    func testZoomFollowsSpeedWithHysteresis() {
        var zoom = SpeedZoom()
        XCTAssertEqual(zoom.update(speedKmh: 30, maneuverClose: false, now: t0), 17.25)
        XCTAssertNil(zoom.update(speedKmh: 47, maneuverClose: false, now: t0.addingTimeInterval(10)),
                     "чуть выше границы 45 — не меняем")
        XCTAssertEqual(zoom.update(speedKmh: 55, maneuverClose: false, now: t0.addingTimeInterval(20)), 16.5)
        XCTAssertNil(zoom.update(speedKmh: 43, maneuverClose: false, now: t0.addingTimeInterval(30)),
                     "чуть ниже 45 — не меняем")
        XCTAssertEqual(zoom.update(speedKmh: 35, maneuverClose: false, now: t0.addingTimeInterval(40)), 17.25)
        XCTAssertEqual(zoom.update(speedKmh: 130, maneuverClose: false, now: t0.addingTimeInterval(41)), nil,
                       "не чаще раза в 4 секунды")
        XCTAssertEqual(zoom.update(speedKmh: 130, maneuverClose: false, now: t0.addingTimeInterval(45)), 15)
    }

    func testZoomInNearManeuver() {
        var zoom = SpeedZoom()
        XCTAssertEqual(zoom.update(speedKmh: 60, maneuverClose: false, now: t0), 16.5)
        XCTAssertEqual(zoom.update(speedKmh: 60, maneuverClose: true, now: t0.addingTimeInterval(1)), 17.25)
        XCTAssertEqual(zoom.update(speedKmh: 60, maneuverClose: false, now: t0.addingTimeInterval(2)), 16.5)
        XCTAssertNil(zoom.update(speedKmh: nil, maneuverClose: false, now: t0.addingTimeInterval(3)))
    }

    func testTraveledPathSkipsJitter() {
        var path = TraveledPath()
        XCTAssertTrue(path.add(lat: 0, lon: 0))
        XCTAssertFalse(path.add(lat: 0.00001, lon: 0), "≈1 м — пропускаем")
        XCTAssertTrue(path.add(lat: 0.0001, lon: 0), "≈11 м — добавляем")
        XCTAssertEqual(path.points.count, 2)
    }
}
