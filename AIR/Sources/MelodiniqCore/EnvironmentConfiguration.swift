import Foundation
import Tracker
import ISRCResolver
import MusicUser
import Pipeline

/// Builds an `EngineConfiguration` from environment variables and the Keychain (the CLI path).
/// The app builds the same thing from its Settings model instead.
public enum EnvironmentConfiguration {
    public struct Setup: Sendable {
        public var configuration: EngineConfiguration
        public var isLive: Bool
        /// Things the user should be told once at startup (not signed in, plain http in use, ...).
        public var notes: [String]
    }

    public static func defaultSupportDirectory() -> URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/melodiniq")
    }

    public static func make(env: [String: String] = ProcessInfo.processInfo.environment, live: Bool, submitUnmatched: Bool,
                            supportDirectory: URL = defaultSupportDirectory()) async throws -> Setup {
        var notes: [String] = []
        let isrc = try ISRCResolver.fromEnvironment(env)

        let library: LibraryProviding
        let history: HistoryProviding?
        do {
            let api = AppleMusicUserAPI(developerTokens: try DeveloperTokenGenerator.fromEnvironment(env), userToken: try UserToken.resolve(env: env))
            library = UserLibraryProvider(api: api, path: supportDirectory.appendingPathComponent("library-index.json").path)
            history = UserHistoryProvider(api: api)
        } catch MusicUserError.noUserToken {
            notes.append("not signed in to Apple Music (run `melodiniq-auth`): library-view plays can't be matched and will follow the unmatched setting")
            library = EmptyLibraryProvider(); history = nil
        }

        let submitter: Submitter
        if live {
            guard let text = env["MELODINIQ_LB_URL"], let url = URL(string: text) else { throw ISRCError.config("--live needs MELODINIQ_LB_URL") }
            let stored = try KeychainUserTokenStore(service: ListenBrainzSubmitter.keychainService, account: "user-token").load()
            guard let token = env["MELODINIQ_LB_TOKEN"] ?? stored, !token.isEmpty else {
                throw ISRCError.config("--live needs a ListenBrainz token: set MELODINIQ_LB_TOKEN or run `melodiniq-auth listenbrainz`")
            }
            let lb = try ListenBrainzSubmitter(baseURL: url, token: token, allowHTTPHosts: ListenBrainzSubmitter.allowedHTTPHosts(env))
            if lb.usesPlainHTTP { notes.append("plain http to \(url.host ?? text), explicitly allowed via MELODINIQ_LB_ALLOW_HTTP_HOST") }
            if try await lb.validateToken() == .invalid { throw ISRCError.config("the server at \(url.host ?? text) rejected the ListenBrainz token") }
            notes.append("LIVE: submitting to \(url.host ?? text)")
            submitter = lb
        } else {
            submitter = DryRunSubmitter()
        }

        return Setup(configuration: EngineConfiguration(supportDirectory: supportDirectory, submitUnmatched: submitUnmatched, isrc: isrc,
                                                        library: library, history: history, submitter: submitter),
                     isLive: live, notes: notes)
    }
}
