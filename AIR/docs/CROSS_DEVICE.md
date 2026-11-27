# Cross-device scrobbling: listen identity, catch-up and iCloud sync

**Status (2026-10-25):** listen identity is built (§1). Play-count catch-up is built and wired into the engine, but only the iPhone app supplies a play-count provider, and it is **off by default** (§2). The iPhone live source and a first iPhone app exist (§7). **CloudKit is on hold (decision 33, 2026-10-26).** It is designed (§9); the portable sync seam built so far, and the CloudKit probe, live on the `cloudkit` branch, not on `main`. The current order of work is §5.
Evidence for every platform claim is in [FINDINGS.md](../FINDINGS.md) ("iOS scrobbling" and the spike runs). Labels as defined in [PORTABILITY.md](PORTABILITY.md): **VERIFIED**, **CHECKED**, **REPORTED**, **LIKELY**, **UNKNOWN**.

## Goals
- Every listen on every device ends up submitted **exactly once**.
- Listens carry exact identity (rule 2) and **honest timing**:
  - *live* listens have real `listened_at` and real play time;
  - *reconstructed* listens are marked as estimates, locally and on the server.
- **No device depends on another being on** (decision 22). The Mac is often asleep or off while the iPhone plays. Each device captures, resolves and submits on its own; sharing only removes duplicates and repeated work.

## 1. Listen identity (shared pipeline)
| Field | Meaning | Built |
|---|---|---|
| `uuid` | Global identity, created when the listen is detected | yes |
| `origin_device` | Stable per-install device ID | yes |
| `provenance` | `live` (observed while playing) or `reconstructed` (inferred afterwards) | yes |
| `timing` | `exact` or `estimated`, plus `timing_method` (e.g. `play-count-diff`) | yes |
| `resolution` | catalog ID, ISRC, how they were obtained | no |
| `state` | today `pending → sending → done / skipped / failed`; planned: `held` (awaiting watermark or review), `duplicate` | partly |

The tracker stays pure (rule 6): it only ever produces `live` listens. Reconstruction is a separate component that emits candidates into the same queue.

**As built (2026-10-08):**
- `ScrobblePipeline.migrate` adds the columns in place and backfills older rows as `live`/`exact` from this install; a second launch changes nothing.
- `PipelineStore.deviceID` is a UUID created on first use and stored in the same database (`store_meta`): per install, not per Apple ID or machine. A fresh install is a new device.
- Enqueueing the same `uuid` twice keeps one row, which makes a repeated reconstruction idempotent.
- Every submitted `single` listen carries `melodiniq_listen_id`, `melodiniq_origin_device`, `melodiniq_provenance`, `melodiniq_timing` and, for estimates, `melodiniq_timing_method` in `additional_info` (`ListenIdentity` in `Tracker`). `playing_now` carries none. Listens submitted before this change have no `melodiniq_*` keys.
- Multi-Scrobbler keeps these keys but does not forward them (FINDINGS "Server-side collision metadata"), so they are an audit trail, not a dedup key. Dedup uses ISRC, catalog ID and time (§9.5).
- Not done: the `resolution` field, the `held`/`duplicate` states, and provenance/origin in the history detail (needs strings, a `ui-preview` render and a real-window check). `ListenRecord` already exposes the fields. The iPhone history shows reconstructed times as "About …" (`Format.when`).

## 2. Capture sources and catch-up
| Source | Device | Produces | When |
|---|---|---|---|
| Playback helper (`AdapterSource`) | Mac | live | while the app runs |
| System player (`SystemPlayerSource`) | iPhone | live | while the app is alive: foreground or briefly backgrounded (keep-alive undecided, PORTABILITY §7.2) |
| **Catch-up** | iPhone today | reconstructed | at engine start and when the app becomes active (throttled to once a minute) |

Catch-up signals:
- **Library play-count / last-played diffs** (built). Library items only; repeats counted, only the last one timed. Verified on the device: +6 for 6 completed loops while suspended (FINDINGS "Third spike run").
- **Recently played** (not built). Per account, exact IDs, no time, repeats collapsed, depth UNKNOWN. The only signal for non-library plays.

**As built (play-count core, `Sources/Pipeline/CatchUp.swift`):**
- `PlayCountSnapshot`/`PlayCountItem` (what a platform reports for library songs), `PlayCountProviding` (the platform seam), the pure `CatchUpPlanner`, and `ScrobblePipeline.catchUp(provider:config:)`. `MelodiniqEngine.catchUp()` runs it when `catchUpEnabled` is on and a provider exists. The iOS provider is `MediaLibraryPlayCounts` (`MPMediaQuery.songs()`, every song including those at count 0). **The Mac has no provider**, so catch-up does nothing there.
- Rule: `unexplained = (count now − count before) − (live plays of that song that finished inside the window)`. Those become `reconstructed`/`estimated` listens (method `play-count-diff`), the most recent first, spaced one track length apart back from `lastPlayedDate` (when the last counted play **ended**; a listen's time is its **start**).
- Guards: the first snapshot is only a baseline (no backfill); disabled means no baseline either. Skipped: a count that fell, a song missing from the baseline unless its `dateAdded` is after it (then its old count was 0), a song with no duration, a last-played date in the future, and a rise whose last-played date is older than the song's previously known last play or more than `maxCountLag` (10 min) before the baseline (Apple's count can show up late; see FINDINGS "Fourth and fifth spike runs"). At most `maxPerItem` (25) per song per run; plays that would have ended before the window are trimmed; a candidate within one track length of a live listen of the same song is dropped.
- Idempotent: a candidate's UUID is a hash of (song, estimated start second), the baseline moves only after queueing, and the queue ignores a repeated UUID.
- Validated against real device numbers: start times within 1.5 s of when the loops began (third spike run); 4 candidates for 4 suspended loops (fifth run).
- Known limits: library songs only; a paused live play can land in the wrong window; Apple's rule for when a play counts is not fully known; count updates can lag by more than a minute.
- **Cannot tell another device's plays from this one's.** Play counts sync between devices (below), so a device would reconstruct the other's plays. That is what §9 would solve; while CloudKit is on hold, do not enable catch-up on two devices.

**Why the iPhone leads catch-up (decision 25):** iOS suspends the app whenever it is not in the foreground (screen lock does not help), so most unobserved plays happen there; the Mac's menu-bar app has few blind spots; when the Mac sleeps only the iPhone can recover anything. "Designated device" applies to account-wide signals (recently played). Play-count catch-up reconstructs only plays the device itself did not observe, but the counts it reads are shared.

**Measured: play counts sync between devices, eventually.** After the iPhone's plays of *Song H* (count 4 → 10 on the phone) the Mac still showed 4 at +30 min; on 2026-10-25 it showed 11 with the iPhone's last-played date. Delay unknown (30 min to 18 days); Mac → iPhone not measured.

## 3. Avoiding duplicates: coverage, watermarks, exact beats estimate
- **Coverage window:** each device records the intervals in which it was observing live. A candidate inside the playing device's coverage is already accounted for.
- **Watermark:** each device publishes "my listens and coverage are uploaded up to T". A reconstructed candidate stays `held` until every known device's watermark has passed it, or a maximum hold (≈ 24 h) sends it to review. A sleeping Mac cannot block the iPhone indefinitely.
- **Exact beats estimate:** before submitting a live listen, check for an already-submitted reconstructed listen of the same catalog ID close by in time; mark the live one `duplicate`, or replace the estimate where the server supports deletion (ListenBrainz has a delete API; Multi-Scrobbler: UNKNOWN).
- How these become records and flows: §9.

## 4. iCloud sync principles (CloudKit private database; on hold, decision 33)
- One container shared by both apps (decision 28: one App ID), a custom zone, `CKSyncEngine` (iOS 17 / macOS 14+, under our floors), which handles offline queues, change tokens and push hints.
- Pushes are hints only (low priority, throttled, dropped after force-quit: CHECKED in Apple's documentation). Each device also fetches when it runs.
- **A live listen is submitted by the device that detected it.** No coordination; sync only makes its state visible.
- **A reconstructed listen needs a claim before submission** (a conditional save; exactly one device wins). This is the cross-device version of the local row claim (decision 15).
- **iCloud unreachable** (signed out, offline, quota): live listens are still submitted; reconstructed ones wait. Nothing is lost.
- **Never synced:** the server token and every other secret (rule 3; iCloud Keychain would be a separate owner decision), and live now-playing state.
- Shared data never loosens matching: a match is exact or refused (rule 2, decision 9).
- Record types and what is (not) synced in the first version: §9.2.

## 5. Order of work (current)
| Step | What | Status |
|---|---|---|
| A | Listen identity and server-visible marking (§1) | **done** (2026-10-08) |
| B | iOS live source and iPhone app (§7, PORTABILITY) | **first version runs on the owner's iPhone**; open: keep-alive and distribution decision (PORTABILITY §7.2), iPad layout, provenance in history, MusicKit/ISRC on iOS via the raw `MusicDataRequest` path |
| C | Catch-up (§2) | play-count catch-up **done, iPhone only, off by default**; not built: recently-played corroboration, held/review state, background scheduling |
| D | CloudKit and dedup (§9) | **on hold** (decision 33, 2026-10-26): resume only on a trigger below. Feasibility **verified** (§8), design **done** (§9), sync seam on the `cloudkit` branch; **server check built** (on `main`) (§9.5, 2026-10-25; catch-up through the app with the check on **works on the owner's iPhone** (owner report, 2026-10-26); the "already scrobbled by another scrobbler" path is untested on a device, and the wait before checking is a setting, default 5 min) |
| — | Turn catch-up on by default | not while D is on hold; the owner may revisit it on the evidence below |
| — | Two-device verification | after D: races, Mac asleep for days, iPhone offline, force-quit |

**Why D is on hold, and what would bring it back (decision 33).** On the owner's setup only the iPhone runs catch-up (the Mac has no play-count provider), so CloudKit's job today would be keeping the Mac's plays out of the iPhone's catch-up. The count-lag guard (§2) drops most of those, because play counts sync slowly, and the server check (§9.5) catches the rest when the account can be read. CloudKit's costs are up front and permanent (entitlements, profiles, an add-only schema, release pipeline). Instead: run iPhone catch-up with the check on and watch (1) listens held in "Waiting for you", (2) listens dropped as already sent by another Melodiniq device, (3) real duplicates on the account (same ISRC within minutes). **Resume D when:** duplicates appear, held listens become a chore, a second device runs catch-up (iPad, a Mac provider), or a cross-device history is wanted. To resume: `git switch cloudkit` and rebase it on `main`; §9.7 there records what is built and what is left.

## 6. How the plan got here (record)
- **2026-10-07, first plan:** Mac first (decision 21): identity, catch-up on the Mac, CloudKit on the Mac, then the iOS app.
- **2026-10-07, reconciliation review:** catch-up contradicted "the API never decides a listen occurred", so AGENTS.md and decision 1 now name it as a flagged exception; "honest timing" needed a server-visible mark (now the `melodiniq_*` keys); reconstruction had to be idempotent (deterministic times and UUIDs); the iOS app depended on none of CloudKit and was moved earlier. That gave the A–D order in §5, which the work has followed.
- **Dedup against the server** was proposed, then withdrawn when the owner's endpoint (Multi-Scrobbler) turned out to have no read-back API (decision 26), then **reinstated on 2026-10-25** as an optional read of a ListenBrainz account downstream of Multi-Scrobbler (decision 31, §9.5).
- **Library-index sync** was planned so the iPhone could skip a ~46-page library crawl; the device spike showed `playbackStoreID` is an exact catalog ID, so it is dropped for now (§9.2).
- **CloudKit** was kept in scope (decision 24), briefly pinned while a Windows edition was considered (decision 29), then committed when Windows was dropped (decision 30).

## 7. The iOS live source and iPhone app as built (step B)
- `SystemPlayerNormalizer` (`Tracker`, portable, tested on the Mac): `PlayerSnapshot` in, `PlaybackEvent`s out. It handles a **stale position at an item change** (ignored until the position moves), **`rate` and `state` disagreeing** (audio counts only when state is playing/seeking *and* rate > 0), and **nothing delivered while suspended** (a burst on return; no loop or start is invented from it). Repeat-one and queued-twice are detected by position wrap.
- **Continuity credit:** when the same item resumes with its position advanced exactly as far as the clock (±2.5 s), the silence is credited (a pause advances less, a seek jumps). The start time stays the real one; repeats during the silence are left to catch-up. Found on the device (Now Playing showed 0:38 for a play 3:05 in); regression fixture `ios-foreground-play-with-stall.jsonl`.
- `SystemPlayerSource` (iOS only): reads `MPMusicPlayerController.systemMusicPlayer` once a second plus on its notifications (the heartbeat keeps running while the user scrolls), feeds the normalizer, and can record every snapshot via `PlayerSnapshotLog` (device session → replay fixture). Needs the Media & Apple Music permission (`source.systemPlayerDenied` otherwise).
- Replay fixtures from real device sessions: `Tests/TrackerTests/Fixtures/ios-*.jsonl` (foreground repeat-one, one listen per loop; a repeat-one stretch across a 233 s suspension credits nothing for the gap; the stall above).
- **iPhone app** `MelodiniqPhone` (`App/project.yml`, `App/iOS/`; iPhone only, iOS 18, same App ID as the Mac app). Shared controller logic is `AppCore` in `MelodiniqCore` (the Mac `AppController` uses it too). `PhoneController` supplies `SystemPlayerSource` + `MediaLibraryPlayCounts` and triggers catch-up. Screens: `PhoneRootView` with Now Playing / History / Settings tabs (`Sources/MelodiniqUI/PhoneScreens.swift`), onboarding as a full-screen cover. Build/install: `scripts/ios-app.sh` (`record` saves session fixtures; `pull` fetches them). Screens are checked in the iPhone 17 Pro Max simulator (`-previewScreens YES`); behaviour on the device.
- **Foreground only:** no keep-alive (owner decision open, PORTABILITY §7.2).

## 8. CloudKit feasibility check: result (2026-10-07)
**Verdict: works.** A Developer ID-signed, hardened-runtime, **non-sandboxed**, notarized and stapled build, launched outside Xcode (Gatekeeper: "Notarized Developer ID"), reached the private database of container `iCloud.com.example.Melodiniq`: account available, zone created, record saved, fetched and deleted.
Probe: `Tools/CloudKitProbe`, run with `scripts/probe-cloudkit.sh devid` (`NOTARIZE=1` to notarize). Both are on the `cloudkit` branch only (decision 33).
Not tested: two devices, `CKSyncEngine`, restore after a fresh install, a CloudKit-linked build of the real app (the real app has no iCloud entitlement yet).

What it took (the release pipeline must repeat all of it):
- **App ID** has iCloud with CloudKit and the container (account change, disclosed per rule 9). Containers cannot be deleted.
- **Entitlements:** `icloud-services = [CloudKit]` and `icloud-container-identifiers`. Export added `icloud-container-environment = Production`, `application-identifier` and `team-identifier` automatically; verify with `codesign -d --ent :-`. No sandbox entitlement is needed.
- **Provisioning profile:** Xcode embeds `embedded.provisionprofile` on export. Restricted entitlements make `xcodebuild archive` need a *development* profile first, and that needs **a registered device**. Without one the archive fails ("Your team has no devices"). The Mac was registered for this check. MusicKit-only builds never needed it.
- **Production schema:** a Developer ID build is always Production, and Production cannot create record types ("Cannot create new type ... in production schema"). Create each record type in the Development schema in the CloudKit Console, then **Deploy Schema Changes** to Production, before any build uses it. Deployed schema can only be added to. Every later schema change repeats this.
- **API gotcha:** `modifyRecords` reports per-record failures in its results and does not throw. Check `saveResults` / `deleteResults`, or a failed save looks like a success (this hid the schema error in the first run of the probe).

Side effects left in the account: the iCloud/CloudKit service on the App ID, the container, the registered Mac, and a deployed `ProbeRecord` type in the production schema (harmless, unused). The probe app uses the real bundle ID, so installing it replaces nothing but shares the container.

## 9. CloudKit and dedup design (step D, committed 2026-10-25): wireframe
**Status: on hold (decision 33).** Design only on `main`; the sync seam (item 2, partly built) is on the `cloudkit` branch. §9.5 (the server check) is built and in use on `main`. Decisions 30, 31 and 33. Evidence: FINDINGS "ListenBrainz read-back through Multi-Scrobbler".

### 9.1 The problem in one table
Every play of a library song raises its play count in the shared iCloud library, whichever device played it. That count is catch-up's main signal, and it does not say where the play happened.

| Where it played | Scrobbled live by | Raises the shared count | Catch-up must | Removed by |
|---|---|---|---|---|
| Mac, Melodiniq running | Melodiniq (Mac) | yes | ignore | local subtraction (built) |
| iPhone, Melodiniq observing | Melodiniq (iPhone) | yes | ignore | **CloudKit**: the other device sees it |
| iPhone, Melodiniq suspended | nobody | yes | **reconstruct** | — |
| Another scrobbler (owner: Apple Music web-app wrapper on Windows) | that scrobbler | yes | ignore | **server check** (§9.5) |
| HomePod, Apple TV, CarPlay without the phone app | nobody | yes | **reconstruct** | — |

Three layers, each removing one kind of false candidate:
1. **Local subtraction** (built): this device's own live listens.
2. **CloudKit** (§9.2–9.4): every Melodiniq device's listens, plus claims so a reconstructed listen is submitted once.
3. **Server check** (§9.5): anything any other scrobbler sent to the same account.

What survives all three is reconstructed: HomePod, Apple TV and suspended-iPhone plays.

### 9.2 Records (CloudKit private database, one custom zone)
Plain fields only (strings, integers, dates, string lists): no `CKReference`, no assets. That keeps the mapping to the portable model trivial. Record names are our own deterministic IDs, so a repeated save is idempotent. **Production schema can only be added to** (§8), so start with the smallest set and add caches later.

| Record type | Record name | Fields | Written by |
|---|---|---|---|
| `Listen` | listen `uuid` | `listenedAt`, `originDevice`, `provenance`, `timing`, `timingMethod`, `catalogID`, `isrc`, `title`, `artist`, `album`, `durationSeconds`, `playedSeconds`, `state` (`pending`/`held`/`submitted`/`duplicate`/`skipped`/`failed`), `claimedBy`, `submittedAt`, `coveredBy` (why a candidate was dropped: `device:<id>` or `server:<isrc>@<ts>`) | the device that detected it (live) or that won the claim (reconstructed) |
| `Device` | device ID | `platform`, `displayName`, `appVersion`, `lastSeen`, `watermark` (my listens and coverage are uploaded up to T), `catchUpEnabled` | each device, for itself |
| `Coverage` | `<deviceID>-<start>` | `deviceID`, `start`, `end` | each device: the intervals it was observing live |

Later, additive only: `ISRCCache` (catalog ID → ISRC), `MatchCache`. Library-index sync is dropped for now: the iPhone gets exact catalog IDs from `playbackStoreID` (FINDINGS "iOS device spike").

**Keep it small (owner, 2026-10-25: avoid bloat).** The private database counts against the user's iCloud storage.
- **No cache record types in the first version.** Every `Listen` already carries `catalogID` and `isrc`, so each device fills its local ISRC cache from the listens it pulls. Add `ISRCCache`/`MatchCache` only if a measurement shows repeated API lookups that this does not cover.
- **`Listen` is kept for good:** it is the cross-device history. Estimate (not measured): well under 1 KB a record, about 11,000 a year at ~30 listens a day, so roughly 10 MB a year. Keep `title`/`artist`/`album` on it, so another device can show the listen without an API lookup per row.
- **`Coverage` is merged and pruned:** each device merges adjacent or overlapping intervals before pushing (a pause or wake must not create a new record), and deletes its own intervals older than 7 days. Coverage only matters until the maximum hold (≈ 24 h) has passed.
- **`Device` records expire:** a device not seen for 90 days stops counting for watermarks and holds (so a wiped or replaced phone cannot block catch-up), and can be removed by hand in Settings. A fresh install is a new device (§1), so this happens on every reinstall.
- **Push on changes that matter, not on ticks:** a listen queued, submitted, claimed or marked duplicate; a coverage interval closed; the watermark at most every few minutes while it moves. Never on heartbeats or position updates.

### 9.3 Seams (portable code; CloudKit stays in one implementation)
- `Pipeline` gets a protocol, roughly:
  ```swift
  public protocol ListenSyncStore: Sendable {
      func push(_ records: [SyncRecord]) async throws -> [SyncPushResult]   // per-record results, never "all or nothing"
      func pull(since: SyncToken?) async throws -> SyncChanges              // records, deletions, next token
      func claim(_ listenID: UUID, device: String) async throws -> ClaimResult  // .won / .lost(by:) / .unavailable
  }
  ```
  `SyncRecord` is a plain enum over listen, device and coverage values. No CloudKit types appear outside the implementation.
- `FakeSyncStore` in tests: in-memory, can be made to lose races, drop pushes, lag, or go away. All merge and claim logic is tested against it first.
- `CloudKitSyncStore` in a new Apple-only target (beside `MusicKitBridge`), on `CKSyncEngine`. Checks `saveResults` per record (§8).
- The engine syncs on launch, wake, foreground, after each submission, and on push hints.

### 9.4 Flows
**Live listen:** detect → queue locally → submit (unchanged) → push a `Listen` record with `state` → other devices pull it and subtract it from their catch-up. No claim needed (§4).

**Reconstructed listen:**
1. The planner finds candidates (built). Each gets an ISRC from the resolver before anything else.
2. **Subtract known listens:** this device's own, plus every pulled `Listen` of the same catalog ID whose time window overlaps. Matching is one-to-one: one known listen explains at most one counted play.
3. **Hold:** state `held` until every known device's `watermark` has passed the candidate's end, and at least *H* has passed (the §9.5 setting, default 5 min, so another scrobbler's submission and Multi-Scrobbler's forwarding can land). Maximum hold ≈ 24 h, then the candidate goes to review, never to auto-submit.
4. **Server check** (§9.5), if configured.
5. **Claim:** save the `Listen` with `claimedBy = me`, conditional on the record not existing (or being unchanged). Lost → mark `duplicate` locally. iCloud unavailable → stay held.
6. Submit, flagged `reconstructed`/`estimated` as now. Push the final `state`.

**Same play reconstructed on two devices:** the candidate UUID hashes (catalog ID, estimated start second) (`CatchUpPlanner.identity`), and both devices derive the start from the same synced `lastPlayedDate`, so they usually produce the **same** UUID and the claim decides. The start can differ by a second (whole-second rounding of `lastPlayedDate − duration`, durations from different APIs), so the claim must also treat "same catalog ID, start within a few seconds, already claimed" as lost. Found while building item 2: a conditional save of the `Listen` record alone cannot do that, so the claim also takes the recording in a 10 s time bucket on two grids offset by 5 s, saved atomically as `Claim` records (an extra record type); two estimates under 5 s apart always share a key. Built and tested on the `cloudkit` branch (`ClaimKeys`).

### 9.5 Other scrobblers: the server check (built 2026-10-25)
One setting, **"Improve compatibility with other scrobblers"**, on by default, shown on the iPhone only while catch-up is on (decision 32). Read-only. Anything that reaches the account counts, whichever client sent it, so nothing here is specific to one setup. Code: `Pipeline/OtherScrobblers.swift`, tests in `OtherScrobblersTests.swift`.
- **Which account:** the server's own, named by `GET /1/validate-token` with the server token (works as-is on listenbrainz.org). **Advanced → ListenBrainz username** overrides it for a server that only forwards to ListenBrainz (Multi-Scrobbler has no read endpoint); that account is read from `api.listenbrainz.org` with **no token**, so the server token never leaves its server. A status line under the setting says whose listens are read, or why they can't be.
- **When:** only `reconstructed` listens, after they resolve, and not before *estimated end + H*, so the other scrobbler's listen has time to arrive. H is **Advanced → Wait before checking** (5, 10, 15, 30 or 60 min; **default 5**, owner 2026-10-26: Multi-Scrobbler forwards almost at once). An outage is covered by the canary, not by H.
- **Fetch** the account's listens in `[start − duration − slack, start + duration + slack]`, slack 60 s (`max_ts` = the upper bound, 100 listens, filtered locally).
- **Covered** if a server listen matches by **ISRC**, or by **Apple catalog ID** (`apple_music_id`, or an `origin_url` on music.apple.com). **Never by title or artist**: the owner's transformer rewrites text (FINDINGS). MusicBrainz recording IDs are not used: our listens never carry one.
- **Not another scrobbler:** this device's own submissions on the server are recognised by `listened_at` (±2 s) plus ISRC or catalog ID, because Multi-Scrobbler drops the `melodiniq_*` keys. The queue now records what each listen was sent with (`sent_isrc`, `sent_catalog_id`). Another Melodiniq device's listen does count, which already prevents some Melodiniq-vs-Melodiniq duplicates before CloudKit.
- **One-to-one:** each server listen covers at most one candidate (`other_scrobbler_claims`). Five counted repeats and two server listens leave three candidates.
- **Canary (fail closed):** "not covered" is believed only after the newest live listen this device sent more than H ago is visible on the account (same `listened_at` and ISRC or catalog ID); trusted for 10 minutes. No such listen yet, or not visible (forwarding broken, wrong account): the candidate **waits** and is retried with backoff. A broken check never turns into duplicates.
- **No ISRC** on the candidate: a catalog-ID match still covers it; finding nothing proves nothing, so it is **held**.
- **Held** (queue state `held`, shown as "Waiting for you" with **Send anyway**): no ISRC, no account to read, no username, or the server refuses the read (e.g. HTTP 404). Send anyway (`requeue`) skips the check for that listen. Held listens are looked at again whenever the engine restarts (a setting changed), so typing the username fixes them without a tap. A listen dropped as covered shows as "Already scrobbled"; Send anyway works there too.
- **Setting off:** catch-up listens are sent as before, with no reads.

### 9.6 How safe this is, honestly
- **Melodiniq vs Melodiniq:** strong. Shared listens and a conditional-save claim are deterministic. The residual case is a device offline for a long time with unsynced live listens; watermarks and the hold cover it.
- **Melodiniq vs another scrobbler:** good on this setup, with conditions. It needs the other scrobbler's listen to reach ListenBrainz within the hold, to carry an ISRC (the owner's wrapper does: 1 of 1 checked), and the read path to work (the canary covers that).
- **Which way it errs:** a wrong "covered" silently loses a real HomePod play; a wrong "not covered" creates a duplicate. The design leans towards losing over duplicating (exact IDs, one-to-one matching, fail closed, review instead of guessing), in line with "never present an estimate as exact".
- **Not solvable here:** a play that nothing scrobbled and that did not raise a play count (a non-library song on a HomePod). Recently-played corroboration (not built) is the only signal for those.

### 9.7 Order of work (on hold after item 1, decision 33)
1. **Done 2026-10-25.** **Server check first, without CloudKit** (`Pipeline`, portable). It already makes single-device catch-up safe against the wrapper. Tests from recorded ListenBrainz JSON (scrub titles). Settings strings in `Localizable.strings` (rule 4).
2. `ListenSyncStore`, `FakeSyncStore`, merge, hold and claim logic, with tests (including the "start off by one second" claim race).
3. `CloudKitSyncStore`. Create the record types in the Development schema, then deploy to Production (**rule 9: disclose before doing it**; additive only). Mac round trip, then restore after a fresh install.
4. iPhone on the same store; two-device verification (races, Mac asleep for days, iPhone offline, force-quit).
5. Then the owner decides whether catch-up becomes on by default.

### 9.8 Open questions (all cross-device questions live here)
- *H* is a setting (default 5 min, §9.5). Still worth knowing: the real forwarding delay (ListenBrainz `inserted_at` against our send time) and when the wrapper sends its scrobble, to check that 5 minutes is enough.
- Should the wrapper put `origin_url = https://music.apple.com/song/<id>` in its scrobbles? Optional; it adds the catalog ID as a second key and keeps it on the server.
- Do Multi-Scrobbler or ListenBrainz drop an identical `(track, listened_at)`? UNKNOWN; test with a deliberate duplicate before relying on it.
- Can the owner's server delete a listen (for "exact replaces estimate", §3)?
- ListenBrainz rate limits for this read pattern (LIKELY fine at a few reads per catch-up run; respect its rate-limit headers).
- Recently-played depth and latency (`melodiniq-probe --watch`), if recently-played corroboration is built.
- Review UI for held candidates: what the owner sees and approves; default policy for uncorroborated candidates. First version (2026-10-25): held rows show "Waiting for you" with Send anyway in History; no separate review screen.
