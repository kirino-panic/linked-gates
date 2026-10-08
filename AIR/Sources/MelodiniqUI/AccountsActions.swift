import SwiftUI
import MelodiniqCore

/// The outcome of checking a server connection: the full message to show, and whether it is good news.
public struct ServerCheck: Sendable, Equatable {
    public var message: String
    public var ok: Bool
    public init(_ message: String, ok: Bool) { self.message = message; self.ok = ok }
}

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
}
