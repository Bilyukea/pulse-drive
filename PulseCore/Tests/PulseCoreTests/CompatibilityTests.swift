import Foundation
import XCTest
@testable import PulseCore

/// Черновики и записи версии 1.7 читаются новой версией.
final class CompatibilityTests: XCTestCase {
    /// Черновик в формате 1.7: без полей, добавленных в Lab 0.2.
    private func legacyDraftData() throws -> Data {
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var draft = TripDraft(start: start, lastAlive: start.addingTimeInterval(600))
        for second in 0...600 {
            draft.addSample(speed: 60, maf: 5, rpm: 2000, at: start.addingTimeInterval(Double(second)))
        }
        let data = try JSONEncoder().encode(draft)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["tripID", "segments", "pendingGpsKm", "obdRunStart", "gpsDrivingUntil", "fuelDeducted"] {
            object.removeValue(forKey: key)
        }
        return try JSONSerialization.data(withJSONObject: object)
    }

    func testLegacyDraftDecodes() throws {
        let draft = try JSONDecoder().decode(TripDraft.self, from: legacyDraftData())
        XCTAssertNil(draft.tripID)
        XCTAssertNil(draft.segments)
        XCTAssertNil(draft.fuelDeducted)
        XCTAssertEqual(draft.distanceKm, 10, accuracy: 0.01, "пробег считается по-старому")
    }

    func testLegacyDraftResumesWithoutLosingDistance() throws {
        let saved = try JSONDecoder().decode(TripDraft.self, from: legacyDraftData())
        var engine = TripEngine()
        let now = saved.lastAlive.addingTimeInterval(30)
        XCTAssertTrue(engine.resume(saved, at: now).isEmpty)
        XCTAssertNotNil(engine.draft?.tripID)
        XCTAssertEqual(engine.draft?.segments?.count, 1)
        XCTAssertEqual(engine.draft?.distanceKm ?? 0, 10, accuracy: 0.01)
        for second in 1...300 {
            _ = engine.obd(OBDReading(rpm: 2000, speed: 60, maf: 5), at: now.addingTimeInterval(Double(second)))
        }
        // Первый отсчёт после перезапуска не интегрируется (как в 1.7): 299 с по 60 км/ч.
        XCTAssertEqual(engine.draft?.distanceKm ?? 0, 10 + 299.0 / 60, accuracy: 0.01)
    }

    func testStaleLegacyDraftIsClosedWithItsDistance() throws {
        let saved = try JSONDecoder().decode(TripDraft.self, from: legacyDraftData())
        var engine = TripEngine()
        let effects = engine.resume(saved, at: saved.lastAlive.addingTimeInterval(3600))
        guard case let .finished(draft, reason)? = effects.first else { return XCTFail("поездка не закрыта") }
        XCTAssertEqual(reason, .recovered)
        XCTAssertEqual(draft.distanceKm, 10, accuracy: 0.01)
        XCTAssertNotNil(draft.tripID)
    }

    func testNewDraftHasStableID() throws {
        let draft = TripDraft(start: Date(), lastAlive: Date())
        let id = try XCTUnwrap(draft.tripID)
        let back = try JSONDecoder().decode(TripDraft.self, from: JSONEncoder().encode(draft))
        XCTAssertEqual(back.tripID, id)
    }
}
