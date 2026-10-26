import Foundation
import Observation
import ISRCResolver
import MusicUser
import Pipeline
import MusicKitBridge

/// The only secret the app keeps: the user's server token. Apple Music needs none (MusicKit supplies its own credentials).
/// It lives in the Keychain under a namespace of its own (the app's bundle ID), separate from the CLI's items, so the app only ever
/// reads items it created itself; reading a different program's item makes macOS ask for the login password.
public struct Secrets: Sendable {
    public var listenBrainzToken: UserTokenStore

    public init(listenBrainzToken: UserTokenStore) { self.listenBrainzToken = listenBrainzToken }

    public static func listenBrainzService(prefix: String = "com.melodiniq") -> String { "\(prefix).listenbrainz" }

    public static func keychain(prefix: String = "com.melodiniq") -> Secrets {
        Secrets(listenBrainzToken: CachedUserTokenStore(KeychainUserTokenStore(service: listenBrainzService(prefix: prefix), account: "user-token")))
    }

    public static func inMemory() -> Secrets { Secrets(listenBrainzToken: InMemoryUserTokenStore()) }
}

/// User-editable, non-secret settings (UserDefaults-backed).
@MainActor @Observable
public final class AppSettings {
    private let defaults: UserDefaults

    public var submitUnmatched: Bool { didSet { defaults.set(submitUnmatched, forKey: "submitUnmatched") } }
    public var listenBrainzURL: String { didSet { defaults.set(listenBrainzURL, forKey: "listenBrainzURL") } }
    /// Allow plain http to exactly the host in `listenBrainzURL` (e.g. a server on a Tailscale network or the local network).
    public var allowPlainHTTP: Bool { didSet { defaults.set(allowPlainHTTP, forKey: "allowPlainHTTP") } }
    public var finishedOnboarding: Bool { didSet { defaults.set(finishedOnboarding, forKey: "finishedOnboarding") } }
    /// Reconstruct plays made while the app could not watch (iPhone only; off by default, opt-in: docs/CROSS_DEVICE.md).
    public var catchUpEnabled: Bool { didSet { defaults.set(catchUpEnabled, forKey: "catchUpEnabled") } }
    /// "Improve compatibility with other scrobblers": before a caught-up play is sent, check the account for the same play from another
    /// scrobbler (docs/CROSS_DEVICE.md §9.5). On by default; it only affects catch-up.
    public var checkOtherScrobblers: Bool { didSet { defaults.set(checkOtherScrobblers, forKey: "checkOtherScrobblers") } }
    /// Advanced: a ListenBrainz username to check instead of the server's own account, for a server that forwards to ListenBrainz
    /// (Multi-Scrobbler can't be read back). Empty: use the account behind the server token.
    public var otherScrobblersUser: String { didSet { defaults.set(otherScrobblersUser, forKey: "otherScrobblersUser") } }
    /// Advanced: how long after a caught-up play ends before the check looks for it, giving other scrobblers time to send it
    /// (owner, 2026-10-26: Multi-Scrobbler forwards almost at once, so 5 minutes by default).
    public var otherScrobblersWaitMinutes: Int { didSet { defaults.set(otherScrobblersWaitMinutes, forKey: "otherScrobblersWaitMinutes") } }
    public static let otherScrobblersWaitChoices = [5, 10, 15, 30, 60]
    /// The Mac Settings pane last shown, so the window reopens on it (HIG: restore the most recently viewed pane). Empty: the first pane.
    public var settingsPane: String { didSet { defaults.set(settingsPane, forKey: "settingsPane") } }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        submitUnmatched = defaults.object(forKey: "submitUnmatched") as? Bool ?? true
        listenBrainzURL = defaults.string(forKey: "listenBrainzURL") ?? ""
        allowPlainHTTP = defaults.bool(forKey: "allowPlainHTTP")
        finishedOnboarding = defaults.bool(forKey: "finishedOnboarding")
        catchUpEnabled = defaults.bool(forKey: "catchUpEnabled")
        checkOtherScrobblers = defaults.object(forKey: "checkOtherScrobblers") as? Bool ?? true
        otherScrobblersUser = defaults.string(forKey: "otherScrobblersUser") ?? ""
        let wait = defaults.integer(forKey: "otherScrobblersWaitMinutes")
        otherScrobblersWaitMinutes = Self.otherScrobblersWaitChoices.contains(wait) ? wait : 5
        settingsPane = defaults.string(forKey: "settingsPane") ?? ""
    }

    public var serverHost: String? { URL(string: listenBrainzURL.trimmingCharacters(in: .whitespaces))?.host }
}

public struct SetupStatus: Equatable, Sendable {
    public var signedInToAppleMusic = false
    public var hasServerConfig = false
    public init(signedInToAppleMusic: Bool = false, hasServerConfig: Bool = false) {
        self.signedInToAppleMusic = signedInToAppleMusic; self.hasServerConfig = hasServerConfig
    }
    /// Apple Music access is all the engine needs to run. Without a server, listens wait in the queue and are sent once one is added.
    public var canRun: Bool { signedInToAppleMusic }
}

/// How the app reaches Apple Music. The real one is MusicKit; tests substitute a stub.
public struct AppleMusicAccess: Sendable {
    public var isAuthorized: @Sendable () -> Bool
    public var storefront: @Sendable () async -> String?
    public var transport: HTTPTransport
    public var authorizer: RequestAuthorizer

    public init(isAuthorized: @escaping @Sendable () -> Bool, storefront: @escaping @Sendable () async -> String?,
                transport: HTTPTransport, authorizer: RequestAuthorizer) {
        self.isAuthorized = isAuthorized; self.storefront = storefront; self.transport = transport; self.authorizer = authorizer
    }

    /// Apple's MusicKit: it attaches the developer and user credentials; the app holds neither.
    public static let musicKit = AppleMusicAccess(isAuthorized: { NativeAppleMusic.isAuthorized },
                                                  storefront: { await NativeAppleMusic.storefront() },
                                                  transport: MusicKitTransport(), authorizer: NativeAuthorizer())
}

/// Used while no server is configured: every submission "fails" as transient, so listens stay queued (and are retried
/// the moment a server is added) instead of being sent anywhere or lost.
struct NoServerSubmitter: Submitter {
    func submit(kind: String, body: Data) async throws { throw SubmitError.transient("no server configured yet") }
}

public enum SettingsConfiguration {
    public static func setupStatus(settings: AppSettings, secrets: Secrets, apple: AppleMusicAccess = .musicKit) async -> SetupStatus {
        // Presence check only: `exists()` never reads the secret, so it never prompts.
        let hasURL = await MainActor.run { URL(string: settings.listenBrainzURL.trimmingCharacters(in: .whitespaces))?.host != nil }
        let hasToken = hasURL && secrets.listenBrainzToken.exists()
        return SetupStatus(signedInToAppleMusic: apple.isAuthorized(), hasServerConfig: hasToken)
    }

    /// Build the engine's dependencies from the user's settings and Keychain.
    public static func make(settings: AppSettings, secrets: Secrets, supportDirectory: URL, apple: AppleMusicAccess = .musicKit,
                            playCounts: PlayCountProviding? = nil) async throws -> EngineConfiguration {
        let (urlText, allowHTTP, unmatched, catchUp) = await MainActor.run {
            (settings.listenBrainzURL.trimmingCharacters(in: .whitespaces), settings.allowPlainHTTP, settings.submitUnmatched, settings.catchUpEnabled)
        }
        let (checkOthers, othersUser, othersWait) = await MainActor.run {
            (settings.checkOtherScrobblers, settings.otherScrobblersUser, settings.otherScrobblersWaitMinutes)
        }
        let storefront = await apple.storefront() ?? "us"
        let isrc = try ISRCResolver(authorizer: apple.authorizer, cachePath: supportDirectory.appendingPathComponent("isrc.sqlite").path,
                                    storefront: storefront, transport: apple.transport)

        let library: LibraryProviding, history: HistoryProviding?
        if apple.isAuthorized() {
            let api = AppleMusicUserAPI(authorizer: apple.authorizer, transport: apple.transport)
            library = UserLibraryProvider(api: api, path: supportDirectory.appendingPathComponent("library-index.json").path)
            history = UserHistoryProvider(api: api)
        } else {
            library = EmptyLibraryProvider(); history = nil
        }

        let submitter: Submitter
        if let url = URL(string: urlText), url.host != nil, let token = try secrets.listenBrainzToken.load(), !token.isEmpty {
            submitter = try ListenBrainzSubmitter(baseURL: url, token: token, allowHTTPHosts: allowHTTP ? Set([url.host].compactMap { $0 }) : [])
        } else {
            submitter = NoServerSubmitter()
        }
        var config = EngineConfiguration(supportDirectory: supportDirectory, submitUnmatched: unmatched, isrc: isrc, library: library,
                                         history: history, submitter: submitter)
        config.playCounts = playCounts
        config.catchUp = CatchUpConfig(enabled: catchUp && playCounts != nil)
        config.otherScrobblers = OtherScrobblersConfig(enabled: checkOthers, account: otherScrobblersAccount(user: othersUser, submitter: submitter),
                                                       hold: TimeInterval(othersWait * 60))
        return config
    }

    /// Whose listens the other-scrobblers check reads. A typed username is read from listenbrainz.org with no token (listens are public
    /// there, and the server token must not go to a host it wasn't made for); otherwise the server's own account, named by validate-token.
    public static func otherScrobblersAccount(user: String, submitter: Submitter) -> ListenAccount? {
        let typed = user.trimmingCharacters(in: .whitespaces)
        if !typed.isEmpty { return ListenAccount(reader: ListenBrainzSubmitter.publicReader(), user: { typed }) }
        guard let server = submitter as? ListenBrainzSubmitter else { return nil }
        return ListenAccount(reader: server, user: {
            if case let .valid(name) = try await server.validateToken() { return name }
            return nil
        })
    }
}
