# Brief: is a Windows edition of Melodiniq feasible? (research task, written 2026-10-25)

> **Withdrawn 2026-10-25: do not run this brief.** The owner decided against a Windows edition (DECISIONS 30). Kept for the record; its "PINNED" reference now means [CROSS_DEVICE.md](CROSS_DEVICE.md) §9.

**For:** an agent starting cold. **Status:** nothing is built or decided. The owner is *contemplating* Windows and wants an evidence-based answer before committing. **Your job is research and small throwaway experiments, not a port.** Read [AGENTS.md](../AGENTS.md) first (hard rules), then [PORTABILITY.md](PORTABILITY.md) §12 (what is already known) and [CROSS_DEVICE.md](CROSS_DEVICE.md) ("PINNED" section and §4).

## 1. The product in one paragraph
Melodiniq scrobbles Apple Music plays to the owner's ListenBrainz-compatible server (Multi-Scrobbler) with an **exact Apple Music catalog ID and ISRC** on every scrobble. The scrobbler is the source of truth for *what happened and when*; the Apple Music API only enriches *what the track is*. It exists today as a macOS menu-bar app and an iPhone app (SwiftUI) over a shared Swift package. A pure tracker decides when a listen happened, a persistent SQLite queue enriches and submits it. The owner wants the same exactness on Windows.

## 2. Hard rules that decide this (each cost something to learn; see AGENTS.md)
1. **Never ship, store or ask for an Apple developer key/token in an app.** On Apple platforms native MusicKit supplies the credentials. This is the rule a Windows edition is most likely to collide with (see §4.1).
2. **No catalog text search / fuzzy matching to find ISRCs.** Plays carry an exact catalog ID, or are resolved by exact-field lookup in the user's *own library* (refuse if ambiguous); otherwise they follow the *submit-unmatched* setting. Never guess.
3. No secret data read just to check presence; the token lives in the platform's secure store.
4. All user-facing text lives in the strings file, never in code.
5. **Report faithfully:** say plainly what was and was not verified. Use the labels from PORTABILITY.md: **VERIFIED** (observed by us), **CHECKED** (read in primary documentation), **REPORTED** (secondary source, forum, press), **LIKELY**, **UNKNOWN**.
6. Disclose anything that changes the owner's machine or accounts (certificates, App ID services, CloudKit dashboard changes, installed tools). Never ask for passwords or tokens in chat.

## 3. What is already known (do not redo; challenge if you find it wrong)
| Fact | Label | Source |
|---|---|---|
| Windows media controls (System Media Transport Controls, SMTC) document music properties: title, artist, album artist, album, track number, genres. **No track ID.** | CHECKED | Microsoft `MusicDisplayProperties` docs |
| Apple Music for Windows gained Windows media controls in 2023 and is labelled a "Preview" | REPORTED | 9to5Mac, 2023-04-25 |
| Whether the Apple Music Windows app publishes any song identifier anywhere (SMTC, UI Automation, files, logs) | **UNKNOWN** | not investigated |
| Apple Music API needs a **developer token** (ES256 JWT signed with a MusicKit `.p8`); library endpoints also need a **Music User Token** from a browser-style `authorize()` (MusicKit JS) | CHECKED | Apple docs |
| Music User Tokens expire after roughly six months with no automatic renewal | REPORTED | one developer-forum post |
| CloudKit private database over the web needs a user *web auth token* from an Apple ID browser sign-in; the server-to-server key reaches the **public** database only | REPORTED | Apple developer forums (2019, 2023+) |
| Developers report unresolved "private db access disabled" and HTTP 421 errors from CloudKit Web Services | REPORTED | Apple developer forums |
| Swift has had an official Windows toolchain with Foundation since 2020 | REPORTED | press and forum posts of that era |
| Whether *this* package builds and tests on today's Windows toolchain | **UNKNOWN** | the search returned only 2018-2020 posts |
| "Portable" targets contain Apple-only imports: `SQLite3` (ISRCResolver, Pipeline), `CryptoKit` (ISRCResolver, Pipeline), `Security` + `Network` (MusicUser), `os` (MelodiniqCore, MelodiniqStrings). No SwiftUI on Windows | VERIFIED | grep, 2026-10-25 |
| Play counts sync between Apple devices (eventually, with last-played date). Not relevant to Windows capture but it is why CloudKit-style sharing exists | VERIFIED | FINDINGS.md |

## 4. Open questions, in the order that could kill the idea
### 4.1 How would a Windows app reach the Apple Music API without breaking rule 1?
Options to evaluate (cost, abuse surface, uptime, what the owner would have to run):
- **A. Owner-run developer-token service** (a tiny stateless signer; short-lived tokens; origin/IP limits; rate limiting). Analyse how a public client could abuse it.
- **B. Owner-run resolver**: the Windows app sends only the *catalog ID* to a service the owner controls (like the CLI path, which holds the key), which returns the ISRC. The app never holds a token. Does that satisfy the *intent* of rule 1? (It is the owner's call; present the trade-off.) What does it lose? (Library-index lookups need the user's Music User Token, so library-only plays would not be resolvable this way.)
- **C. Server-side ISRC enrichment** instead: the app submits `apple_music_id` only and the owner's pipeline looks up the ISRC. Check what Multi-Scrobbler does with unknown keys (it keeps but does not forward them: FINDINGS.md "Server-side collision metadata") and whether this fits the downstream ISRC→Spotify conversion.
- **D. MusicKit JS in an embedded web view/browser** for the user-token part. Note the 6-month expiry.

### 4.2 Can the playing song be identified *exactly* on Windows?
Experiments, cheapest first. Needs a Windows machine with the Apple Music app signed in (ask the owner what is available; do not buy or install paid software without asking):
1. **Dump the SMTC session** of the Apple Music app while it plays: `Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager` → session `SourceAppUserModelId`, `TryGetMediaPropertiesAsync` (every field, plus thumbnail bytes), `GetTimelineProperties` (position, start/end, last-updated), `GetPlaybackInfo` (status, repeat mode, rate). Does anything identify the song? Is the position accurate and how often does it update (the tracker needs about 1 Hz readings and distinguishes loops by position wrap)? What does repeat-one, queue-the-same-song-twice, seek and pause look like?
2. **UI Automation / accessibility tree** of the Apple Music window (Inspect.exe, Accessibility Insights): is a song ID or link exposed anywhere?
3. **Files and logs** the app writes (`%LOCALAPPDATA%\Packages\AppleInc.AppleMusicWin_*`, caches, databases). Read-only inspection of the owner's own data; do not copy contents into the repo (rule 10: personal data).
4. **The web player route:** music.apple.com's page runs MusicKit JS; `MusicKit.getInstance().nowPlayingItem` carries the exact catalog ID. A **browser extension** source could therefore be *exact* on Windows (and anywhere a browser runs). Evaluate stability, how it handles library vs catalog items, background tabs, and whether that matches how the owner listens. (HYPOTHESIS; unverified.)
5. **iTunes COM API** (legacy iTunes for Windows, if present): exposes library persistent IDs, probably not catalog IDs. Check whether Apple Music tracks expose a store ID.
6. If nothing yields an ID: quantify what *exact-field library lookup* (`LibraryIndex`) would resolve and what would be unmatched for the owner's real listening (the owner has ~4,500 library songs and streams a lot; ask for a sample or use the anonymised fixtures).

### 4.3 What would a Windows build of the shared core cost?
- Install the current Swift for Windows toolchain; try `swift build --target Tracker` and `swift test --filter Tracker`, then `Pipeline`, `ISRCResolver`, `MusicUser`. Record every failure. Expected blockers are the Apple-only imports in §3 (replacements are listed in PORTABILITY.md §12). Check `FoundationNetworking`/`URLSession`, `Observation`, `AsyncStream`, `NSLock`, and SQLite linking.
- **Do not edit the repository's portable targets while doing this**: work in a scratch copy or a branch and report what would have to change. Any real change to `Tracker`/`Pipeline` needs a failing test first (see AGENTS.md "Verification").
- Evaluate the alternatives to Swift-on-Windows: (a) Swift core behind a small C ABI with a native shell (WinUI/.NET); (b) swift-winrt; (c) **rewrite the core in another language using the repo's recorded fixtures as the conformance suite** (`Tests/TrackerTests/Fixtures/*.jsonl`, the replay tests, `Tests/PipelineTests`): the tracker's behaviour is specified by real recordings, which are language-neutral; (d) a web/extension-based edition. Recommend one, with the main risk.

### 4.4 Can the cross-device design include a Windows device? (CloudKit is pinned; see CROSS_DEVICE.md)
- The sync model is meant to be **backend-neutral**: plain records keyed by UUID and device ID behind one small store protocol (put/get by UUID; per-device coverage and watermark records; a change feed; an optional compare-and-set claim). Candidate UUIDs are deterministic, so a set-union of records converges without coordination.
- Evaluate backends for a Windows device: **CloudKit Web Services** (needs a CloudKit Dashboard API token for the container `iCloud.com.example.Melodiniq` and a browser sign-in for a web auth token; a deployed production record type `ProbeRecord` already exists from an earlier probe), **an owner-hosted HTTPS service** (the owner already runs a server reachable over Tailscale), or a **shared-folder append-only log**. A small throwaway read of the private zone from a non-Apple client would answer "does CloudKit Web Services work for this container at all". **Any CloudKit Dashboard or account change must be disclosed and approved by the owner first.**
- Windows is a *continuous-capture* device like the Mac (a tray app is not suspended), so it needs live capture and little or no catch-up. State what that implies for the sync design.

### 4.5 Smaller items to settle
Secure token storage (Windows Credential Manager vs DPAPI), auto-start, tray UI, installer and code signing (the Mac needs Developer ID + notarization; what is the Windows equivalent and its cost), plain-http to Tailscale hosts, and whether MusicKit-style authorization UX can exist at all without an Apple device.

## 5. What to deliver
1. A new section **"Windows feasibility (date)"** appended to [FINDINGS.md](../FINDINGS.md): experiments run, raw observations, every claim labelled VERIFIED / CHECKED / REPORTED / LIKELY / UNKNOWN. Keep personal data out (no real library contents, tokens or account identifiers).
2. An update to [PORTABILITY.md](PORTABILITY.md) §12 replacing UNKNOWNs with results.
3. A **recommendation** for the owner: *go*, *no-go* or *conditional go*, with the smallest viable first edition (the "MVP": what plays would be exact, what would not), the architecture choice from §4.3, the biggest remaining risk, and a list of **owner decisions** needed (especially §4.1, which touches hard rule 1).
4. If you built any throwaway tool, put it under `Tools/` with a README saying it is throwaway and how to run it (like `Tools/IOSPlaybackSpike`), and keep generated files out of git.
Commit documentation as you go; do not push without being asked.

## 6. Repo map for orientation
`Sources/Tracker` (events, pure tracker, `AdapterNormalizer`, `SystemPlayerNormalizer`), `Sources/Pipeline` (queue, resolver, submitter, catch-up), `Sources/ISRCResolver`, `Sources/MusicUser`, `Sources/MusicKitBridge` (Apple only), `Sources/MelodiniqCore` (`PlaybackSource`, `AppCore`, engine), `Sources/AdapterSource` (macOS), `Sources/SystemPlayerSource` (iOS). The seams a Windows edition would implement: `PlaybackSource`/`PlaybackEvent`, `RequestAuthorizer`, `HTTPTransport`, `UserTokenStore`, `Submitter`, and (planned) the sync store. How the iOS work was done is a good template: throwaway device spike with a recorder, then recorded sessions as replay fixtures, then the source with tests ([FINDINGS.md](../FINDINGS.md) "iOS device spike" and following; [PORTABILITY.md](PORTABILITY.md) §3, §8).
