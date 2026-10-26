import XCTest
import MelodiniqCore
@testable import MelodiniqUI

/// The status row speaks only when there is something to say. A paused song on screen is not "waiting for activity".
@MainActor
final class SourceStatusHeaderTests: XCTestCase {
    func testHealthyWithASongOnScreenShowsNothingEvenWhenPaused() {
        XCTAssertFalse(SourceStatusHeader.isVisible(status: .running, counts: QueueCounts(), showsTrack: true))
    }

    func testHealthyWithNothingOnScreenSaysItIsWaiting() {
        XCTAssertTrue(SourceStatusHeader.isVisible(status: .running, counts: QueueCounts(), showsTrack: false))
    }

    func testProblemsAndBadgesShowWithASongOnScreen() {
        XCTAssertTrue(SourceStatusHeader.isVisible(status: .unavailable("x"), counts: QueueCounts(), showsTrack: true))
        XCTAssertTrue(SourceStatusHeader.isVisible(status: .running, counts: QueueCounts(failed: 1), showsTrack: true))
        XCTAssertTrue(SourceStatusHeader.isVisible(status: .running, counts: QueueCounts(pending: 2), showsTrack: true))
    }
}
