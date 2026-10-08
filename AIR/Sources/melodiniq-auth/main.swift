// One-time Apple Music sign-in: obtains a Music User Token via MusicKit JS in your browser and stores it in the Keychain.
// Apple Music: needs MELODINIQ_AM_KEY_PATH / _KEY_ID / _TEAM_ID. Subcommands: (none) = sign in, `status`, `logout`.
// ListenBrainz server: `listenbrainz` stores your user token in the Keychain (needs MELODINIQ_LB_URL), `listenbrainz-logout` removes it.
import Foundation
import ISRCResolver
import MusicUser
import Pipeline
import Darwin

func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
let store = KeychainUserTokenStore()
let command = CommandLine.arguments.dropFirst().first ?? "login"

func check(_ gen: DeveloperTokenGenerator, token: String) async {
    let api = AppleMusicUserAPI(developerTokens: gen, userToken: token)
    do {
        let data = try await api.get("/v1/me/storefront")
        let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let id = ((obj?["data"] as? [[String: Any]])?.first?["id"]) as? String ?? "?"
        print("token works; account storefront: \(id)")
    } catch MusicUserError.forbidden {
        print("Apple rejected the user token (403): it is expired/revoked, or the account has no active Apple Music subscription.")
    } catch {
        print("could not verify token: \(error)")
    }
}

func listenBrainzURL() throws -> URL {
    guard let text = ProcessInfo.processInfo.environment["MELODINIQ_LB_URL"], let url = URL(string: text) else {
        throw ISRCError.config("set MELODINIQ_LB_URL to your server's base URL, e.g. https://listens.example.com")
    }
    return url
}
let lbStore = KeychainUserTokenStore(service: ListenBrainzSubmitter.keychainService, account: "user-token")

do {
    switch command {
    case "listenbrainz-logout":
        try lbStore.delete(); print("removed the stored ListenBrainz token")
    case "listenbrainz":
        let url = try listenBrainzURL()
        // Typed into this terminal only (no echo); it goes to the Keychain and to your server, nowhere else.
        guard let raw = getpass("ListenBrainz user token for \(url.host ?? url.absoluteString) (input hidden): ") else { throw MusicUserError.noUserToken }
        let token = String(cString: raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { throw MusicUserError.noUserToken }
        let submitter = try ListenBrainzSubmitter(baseURL: url, token: token, allowHTTPHosts: ListenBrainzSubmitter.allowedHTTPHosts())
        switch try await submitter.validateToken() {
        case .invalid: print("the server rejected that token; nothing saved"); exit(1)
        case let .valid(user): try lbStore.save(token); print("token valid\(user.map { " for user \($0)" } ?? ""); saved to the Keychain")
        case .unsupported: try lbStore.save(token); print("this server has no /1/validate-token; token saved but NOT verified")
        }
    case "logout":
        try store.delete(); print("removed the stored Music User Token")
    case "status":
        guard let t = try store.load() else { print("not signed in"); exit(0) }
        print("a token is stored (\(t.count) chars)")
        await check(try DeveloperTokenGenerator.fromEnvironment(), token: t)
    default:
        let gen = try DeveloperTokenGenerator.fromEnvironment()
        let server = LocalAuthServer(developerToken: try gen.token(lifetime: 3600).token)
        let url = try await server.start()
        print("Open this page and click “Sign in with Apple Music”:\n  \(url.absoluteString)")
        let open = Process(); open.executableURL = URL(fileURLWithPath: "/usr/bin/open"); open.arguments = [url.absoluteString]
        try? open.run()
        let token = try await server.waitForToken()
        try store.save(token)
        print("signed in; token saved to the Keychain (service com.melodiniq.musickit)")
        await check(gen, token: token)
    }
} catch {
    err("error: \(error)"); exit(1)
}
