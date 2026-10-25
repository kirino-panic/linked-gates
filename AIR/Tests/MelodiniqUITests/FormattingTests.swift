import XCTest
import Tracker
import Pipeline
@testable import MelodiniqUI

// AGENTS.md: an estimated time must never be shown as exact. Wording is never asserted (it is hand-edited); structure is.
final class ListenTimeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private func record(_ timing: ListenTiming, _ provenance: ListenProvenance) -> ListenRecord {
        ListenRecord(id: 1, listenedAt: now.addingTimeInterval(-300), track: TrackInfo(title: "T"), state: "done", outcome: nil,
                     provenance: provenance, timing: timing)
    }

    func testAnEstimatedTimeIsNeverShownAsExactInEitherForm() {
        let exact = record(.exact, .live), estimated = record(.estimated, .reconstructed)
        XCTAssertNotEqual(Format.when(estimated, now: now), Format.when(exact, now: now))
        XCTAssertTrue(Format.when(estimated, now: now).contains(Format.when(exact, now: now)))
        XCTAssertNotEqual(Format.whenAbsolute(estimated), Format.whenAbsolute(exact))
        XCTAssertTrue(Format.whenAbsolute(estimated).contains(Format.whenAbsolute(exact)))
    }

    func testAnExactTimeIsUnchanged() {
        let exact = record(.exact, .live)
        XCTAssertEqual(Format.when(exact, now: now), Format.relative(exact.listenedAt, now: now))
        XCTAssertEqual(Format.whenAbsolute(exact), exact.listenedAt.formatted(date: .abbreviated, time: .shortened))
    }
}
