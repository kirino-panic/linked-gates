import Foundation

/// The outcome of checking a server connection: the full message to show, and whether it is good news.
public struct ServerCheck: Sendable, Equatable {
    public var message: String
    public var ok: Bool
    public init(_ message: String, ok: Bool) { self.message = message; self.ok = ok }
}
