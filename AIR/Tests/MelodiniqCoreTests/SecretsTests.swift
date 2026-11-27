import XCTest
import ISRCResolver
import MusicUser
import Pipeline
@testable import MelodiniqCore

/// Counts how often secret *data* is read: every such read of a foreign Keychain item is a password prompt.
private final class CountingStore: UserTokenStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String?
    private(set) var loads = 0
    private(set) var existsCalls = 0
    init(_ token: String? = nil) { self.token = token }
    func load() throws -> String? { lock.lock(); defer { lock.unlock() }; loads += 1; return token }
    func save(_ t: String) throws { lock.lock(); token = t; lock.unlock() }
    func delete() throws { lock.lock(); token = nil; lock.unlock() }
    func exists() -> Bool { lock.lock(); defer { lock.unlock() }; existsCalls += 1; return token != nil }
}

/// Stands in for MusicKit: records the URLs requested and answers every request with an ISRC-bearing song.
private final class StubAppleTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [String] = []
    var requested: [String] { lock.lock(); defer { lock.unlock() }; return urls }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.lock(); urls.append(request.url!.absoluteString); lock.unlock()
        let body = #"{"data":[{"id":"1","type":"songs","attributes":{"isrc":"USABC1234567"}}]}"#
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }
}

private func access(authorized: Bool = true, storefront: String? = "gb", transport: HTTPTransport = StubAppleTransport()) -> AppleMusicAccess {
    AppleMusicAccess(isAuthorized: { authorized }, storefront: { storefront }, transport: transport, authorizer: NativeAuthorizer())
}

@MainActor
final class SecretsTests: XCTestCase {
    private func settings(_ configure: (AppSettings) -> Void = { _ in }) -> AppSettings {
        let s = AppSettings(defaults: UserDefaults(suiteName: "melodiniq.test.\(UUID().uuidString)")!)
        configure(s)
        return s
    }
    private func tempDir() -> URL { URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("melodiniq-secrets-\(UUID().uuidString)") }

    func testSetupStatusNeverReadsSecretData() async {
        let lb = CountingStore("lbt")
        let s = settings { $0.listenBrainzURL = "https://lb.example.com" }
        let status = await SettingsConfiguration.setupStatus(settings: s, secrets: Secrets(listenBrainzToken: lb), apple: access())
        XCTAssertEqual(lb.loads, 0, "setup status read secret data (a Keychain prompt per read)")
        XCTAssertTrue(status.hasServerConfig); XCTAssertTrue(status.signedInToAppleMusic); XCTAssertTrue(status.canRun)
    }

    func testServerTokenIsNotTouchedUntilAServerIsConfigured() async {
        let lb = CountingStore("lbt")
        _ = await SettingsConfiguration.setupStatus(settings: settings(), secrets: Secrets(listenBrainzToken: lb), apple: access())
        XCTAssertEqual(lb.loads + lb.existsCalls, 0)
    }

    func testAppleMusicAccessAloneLetsTheEngineRun() async {
        let status = await SettingsConfiguration.setupStatus(settings: settings(), secrets: Secrets(listenBrainzToken: CountingStore()), apple: access())
        XCTAssertTrue(status.canRun); XCTAssertFalse(status.hasServerConfig)       // no server yet: listens queue up
        let denied = await SettingsConfiguration.setupStatus(settings: settings(), secrets: Secrets(listenBrainzToken: CountingStore()), apple: access(authorized: false))
        XCTAssertFalse(denied.canRun)
    }

    func testBuildingTheEngineReadsTheServerTokenAtMostOncePerProcess() async throws {
        let lb = CountingStore("lbt")
        let secrets = Secrets(listenBrainzToken: CachedUserTokenStore(lb))
        let s = settings { $0.listenBrainzURL = "https://lb.example.com" }
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        // Every settings change restarts the engine; none of the restarts may read the secret again.
        for _ in 0..<5 { _ = try await SettingsConfiguration.make(settings: s, secrets: secrets, supportDirectory: dir, apple: access()) }
        XCTAssertEqual(lb.loads, 1)
    }

    func testNoServerMeansListensWaitInsteadOfBeingSentOrLost() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let lb = CountingStore("lbt")
        let none = try await SettingsConfiguration.make(settings: settings(), secrets: Secrets(listenBrainzToken: lb), supportDirectory: dir, apple: access())
        XCTAssertEqual(lb.loads, 0)
        do { try await none.submitter.submit(kind: "single", body: Data()); XCTFail("must not accept a submission") }
        catch { guard case SubmitError.transient = error else { return XCTFail("\(error)") } }
        // a URL without a token is just as unconfigured
        let noToken = try await SettingsConfiguration.make(settings: settings { $0.listenBrainzURL = "https://lb.example.com" },
                                                          secrets: Secrets(listenBrainzToken: CountingStore()), supportDirectory: dir, apple: access())
        XCTAssertFalse(noToken.submitter is ListenBrainzSubmitter)
        // URL + token → the real submitter
        let ready = try await SettingsConfiguration.make(settings: settings { $0.listenBrainzURL = "https://lb.example.com" },
                                                        secrets: Secrets(listenBrainzToken: CountingStore("t")), supportDirectory: dir, apple: access())
        XCTAssertTrue(ready.submitter is ListenBrainzSubmitter)
    }

    func testOtherScrobblersWaitIsFiveMinutesUnlessChosen() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = Secrets(listenBrainzToken: CountingStore())
        let byDefault = try await SettingsConfiguration.make(settings: settings(), secrets: secrets, supportDirectory: dir, apple: access())
        XCTAssertEqual(byDefault.otherScrobblers.hold, 300)
        XCTAssertTrue(byDefault.otherScrobblers.enabled)
        let hour = try await SettingsConfiguration.make(settings: settings { $0.otherScrobblersWaitMinutes = 60 }, secrets: secrets, supportDirectory: dir, apple: access())
        XCTAssertEqual(hour.otherScrobblers.hold, 3600)
        // A value the picker doesn't offer (an old or hand-edited default) falls back to the default instead of becoming a zero wait.
        let defaults = UserDefaults(suiteName: "melodiniq.test.\(UUID().uuidString)")!
        defaults.set(0, forKey: "otherScrobblersWaitMinutes")
        XCTAssertEqual(AppSettings(defaults: defaults).otherScrobblersWaitMinutes, 5)
    }

    func testSettingsPaneIsRememberedAcrossLaunches() async throws {
        let defaults = UserDefaults(suiteName: "melodiniq.test.\(UUID().uuidString)")!
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, "")
        AppSettings(defaults: defaults).settingsPane = "accounts"
        XCTAssertEqual(AppSettings(defaults: defaults).settingsPane, "accounts")
    }

    func testPlainHTTPNeedsTheExplicitAllowance() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let secrets = Secrets(listenBrainzToken: CountingStore("t"))
        do {
            _ = try await SettingsConfiguration.make(settings: settings { $0.listenBrainzURL = "http://192.168.1.5:9000" }, secrets: secrets, supportDirectory: dir, apple: access())
            XCTFail("plain http without the allowance must be refused")
        } catch { XCTAssertEqual(error as? ListenBrainzSubmitter.ConfigError, .notHTTPS("http://192.168.1.5:9000")) }
        let ok = try await SettingsConfiguration.make(settings: settings { $0.listenBrainzURL = "http://192.168.1.5:9000"; $0.allowPlainHTTP = true }, secrets: secrets, supportDirectory: dir, apple: access())
        XCTAssertTrue(ok.submitter is ListenBrainzSubmitter)
    }

    func testStorefrontComesFromTheAppleAccountAndLookupsGoThroughMusicKit() async throws {
        let dir = tempDir(); defer { try? FileManager.default.removeItem(at: dir) }
        let transport = StubAppleTransport()
        let config = try await SettingsConfiguration.make(settings: settings(), secrets: Secrets(listenBrainzToken: CountingStore()), supportDirectory: dir,
                                                          apple: access(storefront: "gb", transport: transport))
        let isrc = try await config.isrc.resolveISRC("42")
        XCTAssertEqual(isrc, "USABC1234567")
        XCTAssertEqual(transport.requested, ["https://api.music.apple.com/v1/catalog/gb/songs/42?include=albums,artists"])
        // and with no account storefront it falls back rather than failing
        let fallback = StubAppleTransport()
        let c2 = try await SettingsConfiguration.make(settings: settings(), secrets: Secrets(listenBrainzToken: CountingStore()), supportDirectory: dir,
                                                      apple: access(storefront: nil, transport: fallback))
        _ = try await c2.isrc.resolveISRC("43")
        XCTAssertEqual(fallback.requested, ["https://api.music.apple.com/v1/catalog/us/songs/43?include=albums,artists"])
    }

    func testAppAndCLIUseSeparateKeychainItems() {
        XCTAssertEqual(Secrets.listenBrainzService(), ListenBrainzSubmitter.keychainService)      // the CLI's item
        XCTAssertNotEqual(Secrets.listenBrainzService(prefix: "com.example.melodiniq"), Secrets.listenBrainzService())
        XCTAssertEqual(Secrets.listenBrainzService(prefix: "com.example.melodiniq"), "com.example.melodiniq.listenbrainz")
    }
}

final class CachedStoreTests: XCTestCase {
    func testOneBaseReadNoMatterHowManyLoads() throws {
        let base = CountingStore("secret"), c = CachedUserTokenStore(base)
        for _ in 0..<10 { XCTAssertEqual(try c.load(), "secret") }
        XCTAssertEqual(base.loads, 1)
    }

    func testSaveAndDeleteKeepTheCacheHonest() throws {
        let base = CountingStore("old"), c = CachedUserTokenStore(base)
        XCTAssertEqual(try c.load(), "old")
        try c.save("new"); XCTAssertEqual(try c.load(), "new"); XCTAssertEqual(base.loads, 1)
        try c.delete(); XCTAssertNil(try c.load())            // a deleted secret must not linger in memory
        XCTAssertFalse(c.exists())
    }

    func testExistsDoesNotReadAndAnAbsentSecretIsNotCached() throws {
        let base = CountingStore(nil), c = CachedUserTokenStore(base)
        XCTAssertFalse(c.exists()); XCTAssertEqual(base.loads, 0)
        XCTAssertNil(try c.load())
        try base.save("appeared later")
        XCTAssertEqual(try c.load(), "appeared later")        // not stuck on a stale "absent"
    }

    func testKeychainExistsIsAttributeOnly() throws {
        let s = KeychainUserTokenStore(service: "com.melodiniq.test.\(UUID().uuidString)", account: "t")
        XCTAssertFalse(s.exists())
        do { try s.save("secret") } catch { throw XCTSkip("Keychain unavailable here: \(error)") }
        defer { try? s.delete() }
        XCTAssertTrue(s.exists())
        try s.delete()
        XCTAssertFalse(s.exists())
    }
}
