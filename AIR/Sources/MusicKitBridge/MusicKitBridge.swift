import Foundation
import MusicKit
import ISRCResolver

/// Sends Apple Music API requests through Apple's MusicKit framework, which attaches the developer token (vouched for by the app's
/// signature and the MusicKit service on its identifier) and the user's token. The app ships with no key.
public struct MusicKitTransport: HTTPTransport {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let r = try await MusicDataRequest(urlRequest: request).response()
            return (r.data, r.urlResponse)
        } catch let e as MusicDataRequest.Error {
            // Non-2xx from the API: hand back the real status and body so callers' error handling is unchanged.
            return (e.originalResponse.data, e.originalResponse.urlResponse)
        }
    }
}

public enum NativeAppleMusic {
    public static var statusDescription: String { MusicAuthorization.currentStatus.description }

    public static var isAuthorized: Bool { MusicAuthorization.currentStatus == .authorized }

    /// Shows the system "Allow access to Apple Music" sheet when needed.
    public static func requestAuthorization() async -> Bool { await MusicAuthorization.request() == .authorized }

    /// The signed-in account's storefront as a lowercase country code, e.g. "us".
    public static func storefront() async -> String? { try? await MusicDataRequest.currentCountryCode.lowercased() }
}
