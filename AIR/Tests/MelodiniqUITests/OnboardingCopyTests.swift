import XCTest
@testable import MelodiniqUI

final class OnboardingCopyTests: XCTestCase {
    func testPhoneCompletionUsesPhoneInstructionsInBothAccountStates() {
        XCTAssertEqual(OnboardingView.completionBody(isPhone: true, canRun: true).rawValue, "phone.onboarding.ready")
        XCTAssertEqual(OnboardingView.completionBody(isPhone: true, canRun: false).rawValue, "phone.onboarding.needsAppleMusic")
    }

    func testMacCompletionKeepsMenuBarInstructions() {
        XCTAssertEqual(OnboardingView.completionBody(isPhone: false, canRun: true), .onboardingStep3BodyReady)
        XCTAssertEqual(OnboardingView.completionBody(isPhone: false, canRun: false), .onboardingStep3BodyNeedsAppleMusic)
    }
}
