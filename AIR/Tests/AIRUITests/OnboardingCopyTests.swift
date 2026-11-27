import XCTest
@testable import AIRUI

final class OnboardingCopyTests: XCTestCase {
    func testCompletionKeepsMenuBarInstructions() {
        XCTAssertEqual(OnboardingView.completionBody(canRun: true), .onboardingStep3BodyReady)
        XCTAssertEqual(OnboardingView.completionBody(canRun: false), .onboardingStep3BodyNeedsAppleMusic)
    }
}
