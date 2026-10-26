import SwiftUI
import MelodiniqCore

/// What the Settings and onboarding screens need from the app. The app target implements it; previews use `MockAccounts`.
@MainActor
public protocol AccountsActions: AnyObject {
    var setup: SetupStatus { get }
    var launchAtLogin: Bool { get set }
    /// Shows Apple's access sheet, then proves it works with a test lookup. Returns an error message to show, or nil on success.
    func connectAppleMusic() async -> String?
    func saveListenBrainzToken(_ token: String) async -> ServerCheck
    /// A human-readable result, e.g. "Connected as alice" or "The server rejected the token".
    func testServer() async -> ServerCheck
    /// Whether the other-scrobblers check can read the account, e.g. "Checking against alice".
    func testOtherScrobblers() async -> ServerCheck
}
