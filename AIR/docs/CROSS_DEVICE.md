# Cross-device scrobbling: listen identity, catch-up and iCloud sync

**Status:** plan (2026-10-07). **Built so far (step A, 2026-10-08):** listen identity in the queue and the `melodiniq_*` marking on submitted listens (see "Step A as built" below). Everything else below is not built yet. **CloudKit is committed and the dedup design is §9** (2026-10-25). Evidence for every platform claim is in [FINDINGS.md](../FINDINGS.md) ("iOS scrobbling").
Labels as defined in [PORTABILITY.md](PORTABILITY.md): **VERIFIED**, **CHECKED**, **REPORTED**, **LIKELY**, **UNKNOWN**.

## Goals
- Every listen on every device ends up submitted **exactly once**.
- Listens carry exact identity (rule 2) and **honest timing**:
  - *live* listens have real `listened_at` and real play time;
  - *reconstructed* listens are marked as estimates.
- **No device depends on another being on.** In practice the Mac is often asleep or off while the iPhone plays. Each device captures, resolves and submits on its own; sharing only removes duplicates and repeated work.

## 1. Listen identity (shared pipeline)
Today a listen is a row in one device's `pending_listens`, keyed by an autoincrement id. Every listen gains:

| Field | Meaning |
|---|---|
| `uuid` | Global identity, created when the listen is detected |
| `origin_device` | Stable per-install device ID |
| `provenance` | `live` (observed while playing) or `reconstructed` (inferred afterwards) |
| `timing` | `exact` or `estimated` (and the method: play-count diff, history first-seen, track-length estimate) |
| `resolution` | catalog ID, ISRC, how they were obtained (adapter/system player, `LibraryIndex`, history tiebreak) |
| `state` | `pending` / `held` (awaiting review or watermark) / `submitted` / `duplicate` / `failed` / `skipped` |

The tracker stays pure (rule 6): it only ever produces `live` listens.
Reconstruction is a separate component that emits candidates into the same queue.

## 2. Capture sources
| Source | Device | Produces | When |
|---|---|---|---|
| Playback helper (`AdapterSource`) | Mac | live | while the app runs (exists today) |
| System player (`SystemPlayerSource`) | iPhone | live | while the app runs: foreground, briefly backgrounded, or kept alive (keep-alive undecided, PORTABILITY §7.2) |
| **Catch-up** | both | reconstructed | at launch, on wake, on background refresh, periodically |

**Catch-up** reads two signals and turns what is left unexplained into candidates:
- **Recently played** (per account, so it sees every device). Exact IDs, no time, repeats collapsed, depth UNKNOWN.
- **Library play-count / last-played diffs.** Library items only; repeats counted, only the last one timed.

Corroborated candidates (both signals agree, or a library play-count jump) may auto-submit. Others follow a review policy like the *submit-unmatched* setting: held, never guessed.

On the Mac this has value before any iOS app exists: it recovers plays from while Melodiniq was not running, and plays from the iPhone, HomePod and CarPlay.

## 3. Coverage windows and watermarks (how duplicates are avoided)
- **Coverage window:** each device records the intervals in which it was observing live ("iPhone observed 14:02–14:47").
  A candidate inside the playing device's coverage is already accounted for and is dropped; one in a gap is a real miss.
- **Watermark:** each device publishes "my listens and coverage are uploaded up to time T".
  A reconstructed candidate at time *t* stays `held` until every known device's watermark has passed *t*, or a maximum hold (≈ 24 h, tunable) expires. A sleeping Mac then cannot block the iPhone indefinitely.
- **Exact beats estimate.** Before a device submits a live listen, it checks for an already-submitted reconstructed listen of the same catalog ID close by in time.
  If one exists, the live listen is marked `duplicate`, or replaces the estimate where the server supports deletion. ListenBrainz has a delete-listen API; the owner's server: UNKNOWN.
- **Server check.** Before submitting a reconstructed listen, compare against the server's own recent listens.

## 4. iCloud sync (CloudKit private database)
- One container shared by both apps, a custom zone, `CKSyncEngine` (iOS 17 / macOS 14+, under our floors). It handles offline queues, change tokens and push hints.
- Pushes are hints only (low priority, throttled, dropped after force-quit: CHECKED in Apple's documentation). Each device also fetches when it runs.

What syncs:

| Record | Notes |
|---|---|
| Listen | All §1 fields. The resolved catalog ID/ISRC travel with it, so one device's resolution is visible everywhere |
| Coverage window, watermark | Per device |
| ISRC cache (catalog ID → ISRC) | Catalog facts; saves API calls |
| Match cache (track fingerprint → catalog ID, ISRC) | Each device benefits from the other's matches |
| Library index (title/artist/album/duration → catalog ID) | Cache with a timestamp. Saves the iPhone a full library crawl (≈46 pages for 4561 songs), which does not fit a ~30 s background slot. Refresh-on-miss and the grace period for just-added songs stay, on whichever device sees the miss |
| **Not synced:** server token and any secret | Entered once per device. Syncing via iCloud Keychain (`kSecAttrSynchronizable`) would change Keychain behaviour (rule 3): separate owner decision |

Submission rules:
1. **A live listen is submitted by the device that detected it.** No coordination needed; sync just makes its state visible everywhere.
2. **A reconstructed listen needs a claim before submission:** a save with `ifServerRecordUnchanged` (optimistic concurrency). Exactly one device wins a race. This is the cross-device version of the local atomic row claim (decision 15).
3. **iCloud unreachable** (signed out, offline, quota): each device still submits its own live listens. Reconstructed listens wait. Nothing is lost; status appears late.

Shared caches never loosen matching. A match is exact or refused (rules 2, decision 9); sharing only avoids repeating work.

## 5. Order of work (Mac first, decided 2026-10-07)
Platform-neutral work is built and verified on the Mac (signed build available), then the iOS port is a source plus a shell.
0. **In parallel, early: iOS device spike (first run done 2026-10-07, results in FINDINGS.md "iOS device spike"; `playbackStoreID` is the exact catalog ID for the library items tried, so §6.1 item 6 leans towards no library-index sync).** A throwaway logger on the owner's iPhone: is `playbackStoreID` the exact catalog ID for library-view plays; can repeat-one be seen; notification behaviour on backgrounding. The answers shape §1's fields, so get them before the schema is final.
1. **Listen identity** (§1) in `Pipeline`: fields, migration of the existing queue, tests. History UI shows provenance and origin.
2. **Catch-up on the Mac** (§2): reconstructed candidates from recently played + library play counts, coverage windows from the adapter session, review policy, tests from recorded probes.
   First measure recently-played latency and depth (`melodiniq-probe --watch`).
3. **CloudKit on the Mac** (§4):
   - **First verify CloudKit works for a Developer ID–signed app** (UNVERIFIED). This adds an iCloud capability to the App ID (rule 9: disclose).
   - Then merge/claim logic behind a protocol, tested with a fake store; real round trip on one device, including restore after a fresh install.
4. **iOS app**: `SystemPlayerSource`, event recorder and replay fixtures, iOS catch-up, the factored controller, adapted screens (PORTABILITY §5–§6, §8).
5. **Two-device verification:** races, watermarks, Mac asleep for days, iPhone offline, force-quit.
6. **Keep-alive decision** (PORTABILITY §7.2) with measured battery cost.

## 6. Review notes and a proposed smaller path (2026-10-07, reviewer; **proposal, awaiting owner approval**)
Sections 1–5 are unchanged and remain the recorded plan until the owner approves a change. This section records what reconciling them with the rest of the repo turned up.

### 6.1 Problems found
1. **Principle conflict (resolved in the docs).** AGENTS.md and decision 1 said the API never decides that a listen occurred. Catch-up does exactly that: a play shows up in recently-played, or a play count rises.
   If built, this is a deliberate exception, limited to listens flagged `reconstructed`; AGENTS.md and decision 1 now say so.
2. **"Honest timing" exists only locally.** §1 marks a listen `estimated` in the app's own database, but nothing says how the *server* learns that, so downstream statistics would count an estimated time as a real one.
   Proposed: submit reconstructed listens with `additional_info` keys (ListenBrainz keeps unknown keys): `melodiniq_provenance: "reconstructed"`, `melodiniq_timing: "estimated"` plus the method, and `melodiniq_origin_device` on **every** listen, live ones included.
3. **Reconstruction must be idempotent.** The same unexplained play seen on two runs, or by two devices, must yield the same `listened_at`, or the server stores it twice. Derive the estimated time deterministically from the evidence
   (the library `lastPlayedDate` when present, otherwise a fixed rule on first-seen time rounded to a bucket) and key each candidate by (catalog ID, bucket).
4. **The order puts the most valuable piece last.** §5 builds CloudKit on the Mac before the iOS app exists, yet the iOS live source and shell depend on none of it.
5. **CloudKit's cost is understated.** It needs the iCloud capability and a provisioning profile (restricted entitlements). The verified Mac setup has neither: MusicKit needs neither. Under Developer ID it is unverified and touches the release pipeline.
   The CloudKit schema must also be deployed to production in the CloudKit Dashboard before release builds can use it.
6. **The library-index sync premise is untested.** §4 syncs the library index so the iPhone avoids a ~46-page crawl. If `playbackStoreID` is the exact catalog ID for library-view plays (device-spike question 2), the iPhone may not need the index at all.
   An incremental, resumable crawl spread over several background slots is another alternative. Decide after the spike.

### 6.2 Proposed smaller path (same goals)
Make the **ListenBrainz server the coordination point**, and add machinery only when measurement shows a need.
- **Dedup against the server first.** §3's "server check" becomes the primary mechanism: before submitting any reconstructed candidate, ask the server for recent listens of the same recording within ± (track duration + slack) of the estimate, and drop the candidate if one exists.
  Live listens are submitted seconds after the threshold, so a short hold on candidates covers the race.
- **One designated catch-up device** (a setting; default the iPhone when the iOS app is installed, else the Mac), so two devices never reconstruct the same account-wide history. Per-device library play-count diffs are naturally per-device.
- **Deterministic estimated times** (6.1 item 3), so even a rare double submission is the same listen.
- **Catch-up is opt-in**, flagged on the server (6.1 item 2), with a cap and an expiry on held candidates.
- **Keep from §1:** uuid, origin device, provenance and timing in the queue. They are cheap, every variant needs them, and the existing queue should be migrated early.
- **CloudKit stays in scope (owner, 2026-10-07)** for cross-platform history, cross-device claims and shared caches. It is sequenced after the identity fields and a Developer ID feasibility check, not dropped. Disclose the capability (rule 9).

### 6.3 Proposed order
- **A.** Identity fields and the server-visible marking in `Pipeline` (on the Mac). In parallel, the iOS device spike (§5 step 0).
- **B.** The iOS live source and shell ([PORTABILITY.md](PORTABILITY.md) §3–§6), a personal/ad-hoc build first (keep-alive decision, PORTABILITY §7.2).
- **C.** Catch-up: opt-in, designated device, server dedup. Mac first, then iOS.
- **D.** CloudKit (owner-confirmed): first the Developer ID feasibility check and the schema, then claims, history and shared caches, tested with a fake store before a real two-device round trip. Measure duplicates and crawl cost to tune it, not to decide whether to build it.

Relative to §5: steps 0 and 1 are kept, step 2 (catch-up) moves after the iOS app, and step 3 (CloudKit) becomes D, but run its Developer ID feasibility check early (alongside A), because a failure there changes the design.

## 7. Owner direction and endpoint findings (2026-10-07)
- **Collision metadata (owner idea):** feasible only at first submission. ListenBrainz has no edit endpoint. The owner's endpoint is Multi-Scrobbler: it keeps custom `additional_info` keys but does not forward them, and offers no way to read listens back (FINDINGS). So §6.2 "dedup against the server" is withdrawn. *(2026-10-25: reinstated in a different form. A ListenBrainz account downstream of Multi-Scrobbler can be read; see §9.5.)*
- **What replaces it:** (1) deterministic estimated `listened_at` (§6.1 item 3), so a repeated reconstruction is the same listen; (2) one designated catch-up device; (3) `melodiniq_origin_device`, `melodiniq_provenance`, `melodiniq_timing` on every listen as an audit trail; (4) the local queue and CloudKit (later) for cross-device claims.
- **iPhone-led catch-up (owner):** the iPhone is the default catch-up device (decision 25). The Mac does live capture and, with no iPhone registered, its own catch-up.
- Whether Multi-Scrobbler de-duplicates identical `(track, listened_at)` is UNKNOWN; test with a deliberate duplicate submission before relying on it.

## Step A as built (2026-10-08)
- `pending_listens` gained `uuid` (unique), `origin_device`, `provenance` (`live`/`reconstructed`), `timing` (`exact`/`estimated`), `timing_method`. `ScrobblePipeline.migrate` adds them in place and backfills older rows as `live`/`exact` from this install; a second launch changes nothing.
- `PipelineStore.deviceID`: a UUID created on first use and stored in the same database (`store_meta`), so it is per install, not per Apple ID or machine. A fresh install is a new device.
- `enqueue(... uuid:provenance:timing:timingMethod:)`: enqueueing the same `uuid` twice keeps one row, which is what makes a repeated reconstruction idempotent.
- Every submitted `single` listen carries `melodiniq_listen_id`, `melodiniq_origin_device`, `melodiniq_provenance`, `melodiniq_timing` and, for estimates, `melodiniq_timing_method` in `additional_info` (`ListenIdentity` in `Tracker`). `melodiniq_listen_id` goes beyond the three keys named in §7: it is the audit-trail handle for one listen. `playing_now` is not a listen and carries none.
- Not done yet: the `resolution` field and the `held`/`duplicate` states (nothing sets them until catch-up exists), and showing provenance/origin in the history UI (needs strings, a `ui-preview` render and a real-window check). `ListenRecord` already exposes the fields.
- Existing server-side rows from before this change have no `melodiniq_*` keys; only new submissions are marked.

## Step C, first slice as built (2026-10-07): play-count catch-up core
Portable and tested; **not wired into the engine, the app or any provider yet**, so nothing reconstructs listens in the running app.
- `Sources/Pipeline/CatchUp.swift`: `PlayCountSnapshot`/`PlayCountItem` (what a platform adapter reports for library songs), `PlayCountProviding` (the platform seam), the pure `CatchUpPlanner`, and `ScrobblePipeline.catchUp(provider:config:)`.
- Rule: `unexplained = (count now − count before) − (live plays of that song that finished inside the window)`; those become `reconstructed`/`estimated` listens (method `play-count-diff`), the most recent first, spaced one track length apart back from `lastPlayedDate` (which is when the last counted play **ended**; a listen's time is its **start**).
- Guards: the first snapshot is only a baseline (no backfill); disabled means no baseline either; a count that rose with a last-played date older than the song's previously known last play or more than `maxCountLag` (10 min) before the baseline (Apple's count can show up late, so a small allowance is deliberate; this cannot tell another device's synced plays apart, which is what CloudKit is for), a count that fell, a song new to the library, a song with no duration, and a last-played date in the future are all skipped; at most `maxPerItem` (25) per song per run; plays that would have ended before the window are trimmed; a candidate that starts within one track length of a live listen of the same song is dropped.
- Idempotent: a candidate's UUID is a hash of (song, estimated start second), the baseline moves only after queueing, and the queue ignores a repeated UUID, so an interrupted or repeated run queues each listen once.
- Validated against the third spike run: replaying its real numbers gives start times within 1.5 s of when the loops actually began.
- **Not built:** the platform providers (iOS `MPMediaQuery`; a Mac provider would use the iTunes library, whose play-count behaviour is unverified), the opt-in setting and designated-catch-up-device logic, recently-played corroboration, held/review state, scheduling (launch, wake, background refresh), and history UI for provenance.
- Known limits: library songs only; a paused live play can land in the wrong window (the overlap rule covers the common case, not every one); Apple's rule for when a play counts is not fully known (a pass that started 30% in and reached the end was counted); count updates can lag by more than a minute.

## Step B, first slice as built (2026-10-07): the iOS live source
- `Sources/Tracker/SystemPlayerNormalizer.swift` (portable, tested on the Mac): `PlayerSnapshot` (one reading of the system player) in, `PlaybackEvent`s out. It absorbs three quirks seen on the device: a **stale position at an item change** (ignored until the position moves), **`rate` and `state` disagreeing** (audio counts only when state is playing/seeking *and* rate > 0), and **nothing delivered while suspended** (a burst on return; no loop or start is invented from it, and the tracker credits no gap). Repeat-one and queued-twice are detected by position wrap, as on the Mac.
- `Sources/SystemPlayerSource/SystemPlayerSource.swift` (iOS only; compiles to nothing on macOS): reads `MPMusicPlayerController.systemMusicPlayer` once a second plus on its notifications, feeds the normalizer, optionally records every snapshot via `PlayerSnapshotLog` (device session → replay fixture). Needs the Media & Apple Music permission; without it the status says so (`source.systemPlayerDenied`).
- Tested against two **real device sessions** (`Tests/TrackerTests/Fixtures/ios-repeat-one-*.jsonl`, trimmed from the spike logs): foreground repeat-one gives exactly one listen per loop, 50.8 s apart; a repeat-one stretch that spans a 233 s suspension credits nothing for the gap.
- **Verified:** the normalizer logic against recorded device data. **Not verified:** `SystemPlayerSource` running on a device (it is compiled for iOS only). Foreground only: no keep-alive (PORTABILITY §7.2 is still the owner's call).
- `MediaLibraryPlayCounts` (iOS only): a `PlayCountProviding` over `MPMediaQuery.songs()`, every song including those at count 0 (a song missing from the baseline would have its first play ignored). The spike app has a **catch-up dry run** that runs the real catch-up against the real library with nothing able to send (stub resolver and submitter, throwaway database).
- **iOS app shell, first version (2026-10-25):** target `MelodiniqPhone` in `App/project.yml` (iPhone only, iOS 18, same App ID as the Mac app: **owner decision 2026-10-25, keep one App ID**, which also keeps the CloudKit container and iCloud service already enabled on it usable from both apps). Shared controller logic is now `AppCore` in `MelodiniqCore` (the Mac `AppController` uses it too; verified on a signed Mac build). `PhoneController` supplies `SystemPlayerSource` + `MediaLibraryPlayCounts` and triggers catch-up when the engine starts and whenever the app becomes active (throttled to once a minute). Screens: `PhoneRootView` with Now Playing / History / Settings tabs (`Sources/MelodiniqUI/PhoneScreens.swift`), onboarding as a full-screen cover. Catch-up is a Settings toggle, **off by default**. Reconstructed listens show their time as "About …" (`Format.when`, tested). Build/install: `scripts/ios-app.sh` (`record` adds `-recordSessions YES` to save a session fixture; `pull` fetches them). No simulator runtimes are installed on this Mac, so the UI is checked on the device.
- **Continuity credit (2026-10-25):** the first device run showed Now Playing at 0:38 of credit for a play that Apple Music had at 3:05, because the app credits no time while suspended and the user was in the Music app. `SystemPlayerNormalizer` now credits a silence when the same item resumes with its position advanced exactly as far as the clock (±2.5 s): a pause makes it advance less and a seek makes it jump, so it must have played throughout. The start time stays the real one. Repeats during the silence break the match and are left to catch-up. Note the Now Playing number is *credited listening time toward the scrobble point*, not the song position.
- Not built: iPad layout, provenance/origin in the history detail, the keep-alive decision, CloudKit, "same song queued twice" fixture, MusicKit-based ISRC path on iOS (use the raw `MusicDataRequest` path per FINDINGS).

## Decision record: why the iPhone leads catch-up, and what CloudKit is for (2026-10-07)
- **iPhone-led stays**, for reasons the spikes added: iOS suspends the app whenever it is not in the foreground (screen lock does not help), so most unobserved plays happen there; the Mac's always-on menu-bar app has few blind spots; when the Mac sleeps only the iPhone can recover anything; and the iPhone's local play-count diff is the verified signal (+6 for 6 completed loops, FINDINGS "Third spike run").
- **"Designated device" applies to account-wide sources** (recently-played, not built). Play-count catch-up is per device: counts are local to each device's library, so each device reconstructs only its own unobserved plays.
- **Measured: play counts DO sync between devices, eventually.** Right after the iPhone's plays of *Song H* (count 4 → 10 on the phone) the Mac still showed 4 (checked at +30 min, last played Sep 9 2025). On 2026-10-25 the Mac shows **11**, last played **2026-10-07 20:36:22**, which is the iPhone's last play of that session (the 11th is the loop that finished just after the test). So the iPhone's plays reached the Mac with their last-played date. The delay is unknown (somewhere between 30 minutes and 18 days); direction Mac → iPhone not measured.
- **Risk, now confirmed to be real** (counts sync, with an unknown delay): a device would see the other device's plays as unexplained and reconstruct duplicates, because a rise with a recent last-played date passes the sync-artifact guard. Neither device can tell without knowing the other's live listens. That risk is the same whichever device leads.
- **Owner's position: CloudKit (step D) is the best way to prevent collisions**, by sharing each device's listens (live and reconstructed) so catch-up can subtract another device's plays and claim candidates exactly once (§4). Until D exists, catch-up should stay opt-in and the Mac count should be re-checked; if counts turn out to sync, do not enable catch-up on both devices before D.

## Open questions
- ~~CloudKit on a Developer ID–signed Mac build~~ **Verified 2026-10-07, see §8.** The fallbacks (Mac App Store build, or Mac local with the iPhone as claim authority) are not needed.
- Recently-played depth and latency (catch-up frequency depends on them).
- Does the owner's ListenBrainz-compatible server support deleting a listen (for "exact replaces estimate")?
- Maximum hold for reconstructed listens; default review policy for uncorroborated candidates.
- Multi-Scrobbler duplicate rules (no read-back exists; see §7).

## 8. CloudKit feasibility check: result (2026-10-07)
**Verdict: works.** A Developer ID-signed, hardened-runtime, **non-sandboxed**, notarized and stapled build, launched outside Xcode (Gatekeeper: "Notarized Developer ID"), reached the private database of container `iCloud.com.example.Melodiniq`: account available, zone created, record saved, fetched and deleted.
Probe: `Tools/CloudKitProbe`, run with `scripts/probe-cloudkit.sh devid` (`NOTARIZE=1` to notarize).
Not tested: two devices, `CKSyncEngine`, restore after a fresh install, a CloudKit-linked build of the real app.

What it took (the release pipeline must repeat all of it):
- **App ID** has iCloud with CloudKit and the container (account change, disclosed per rule 9). Containers cannot be deleted.
- **Entitlements:** `icloud-services = [CloudKit]` and `icloud-container-identifiers`. Export added `icloud-container-environment = Production`, `application-identifier` and `team-identifier` automatically; verify with `codesign -d --ent :-`. No sandbox entitlement is needed.
- **Provisioning profile:** Xcode embeds `embedded.provisionprofile` on export. Restricted entitlements make `xcodebuild archive` need a *development* profile first, and that needs **a registered device**. Without one the archive fails ("Your team has no devices"). The Mac was registered for this check. MusicKit-only builds never needed it.
- **Production schema:** a Developer ID build is always Production, and Production cannot create record types ("Cannot create new type ... in production schema"). Create each record type in the Development schema in the CloudKit Console, then **Deploy Schema Changes** to Production, before any build uses it. Deployed schema can only be added to. Every later schema change repeats this.
- **API gotcha:** `modifyRecords` reports per-record failures in its results and does not throw. Check `saveResults` / `deleteResults`, or a failed save looks like a success (this hid the schema error in the first run of the probe).

Side effects left in the account: the iCloud/CloudKit service on the App ID, the container, the registered Mac, and a deployed `ProbeRecord` type in the production schema (harmless, unused; the real schema will be designed separately). The probe app uses the real bundle ID, so installing it replaces nothing but shares the container.

## 9. CloudKit and dedup design (step D, committed 2026-10-25): wireframe
**Status:** design only, nothing built. Decisions 30 and 31. This replaces the "PINNED" section older notes point to (it was never written). Evidence: FINDINGS "ListenBrainz read-back through Multi-Scrobbler".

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
Plain fields only (strings, integers, dates, string lists): no `CKReference`, no assets. That keeps the mapping to the portable model trivial, and keeps the record shape readable by any client later. Record names are our own deterministic IDs, so a repeated save is idempotent. **Production schema can only be added to** (§8), so start with the smallest set and add caches later.

| Record type | Record name | Fields | Written by |
|---|---|---|---|
| `Listen` | listen `uuid` | `listenedAt`, `originDevice`, `provenance`, `timing`, `timingMethod`, `catalogID`, `isrc`, `title`, `artist`, `album`, `durationSeconds`, `playedSeconds`, `state` (`pending`/`held`/`submitted`/`duplicate`/`skipped`/`failed`), `claimedBy`, `submittedAt`, `coveredBy` (why a candidate was dropped: `device:<id>` or `server:<isrc>@<ts>`) | the device that detected it (live) or that won the claim (reconstructed) |
| `Device` | device ID | `platform`, `displayName`, `appVersion`, `lastSeen`, `watermark` (my listens and coverage are uploaded up to T), `catchUpEnabled` | each device, for itself |
| `Coverage` | `<deviceID>-<start>` | `deviceID`, `start`, `end` | each device: the intervals it was observing live |

Later, additive only: `ISRCCache` (catalog ID → ISRC), `MatchCache`. Library-index sync is dropped for now: the iPhone gets exact catalog IDs from `playbackStoreID` (FINDINGS "iOS device spike").

Not synced, unchanged: server tokens and every other secret (rule 3), and live "now playing" state (per device, changes every second).

**Keep it small (owner, 2026-10-25: avoid bloat).** The private database counts against the user's iCloud storage.
- **No cache record types in the first version.** Every `Listen` already carries `catalogID` and `isrc`, so each device fills its local ISRC cache from the listens it pulls. Add `ISRCCache`/`MatchCache` only if a measurement shows repeated API lookups that this does not cover.
- **`Listen` is kept for good:** it is the cross-device history. Estimate (not measured): well under 1 KB a record, about 11,000 a year at ~30 listens a day, so roughly 10 MB a year. Keep `title`/`artist`/`album` on it, so another device can show the listen without an API lookup per row.
- **`Coverage` is merged and pruned:** each device merges adjacent or overlapping intervals before pushing (a pause or wake must not create a new record), and deletes its own intervals older than 7 days. Coverage only matters until the maximum hold (≈ 24 h) has passed.
- **`Device` records expire:** a device not seen for 90 days stops counting for watermarks and holds (so a wiped or replaced phone cannot block catch-up), and can be removed by hand in Settings. A fresh install is a new device (step A), so this happens on every reinstall.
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
- `CloudKitSyncStore` in a new Apple-only target (beside `MusicKitBridge`), on `CKSyncEngine`. Checks `saveResults` per record (§8: `modifyRecords` does not throw on per-record failures).
- The engine syncs on launch, wake, foreground, after each submission, and on push hints (hints only: CHECKED, §4).

### 9.4 Flows
**Live listen:** detect → queue locally → submit (unchanged) → push a `Listen` record with `state` → other devices pull it and subtract it from their catch-up. No claim needed (§4 rule 1).

**Reconstructed listen:**
1. The planner finds candidates (built). Each gets an ISRC from the resolver before anything else.
2. **Subtract known listens:** this device's own, plus every pulled `Listen` of the same catalog ID whose time window overlaps. Matching is one-to-one: one known listen explains at most one counted play.
3. **Hold:** state `held` until every known device's `watermark` has passed the candidate's end, and at least *H* has passed (default 30 min, so another scrobbler's submission and Multi-Scrobbler's forwarding can land). Maximum hold ≈ 24 h, then the candidate goes to review, never to auto-submit.
4. **Server check** (§9.5), if configured.
5. **Claim:** save the `Listen` with `claimedBy = me`, conditional on the record not existing (or being unchanged). Lost → mark `duplicate` locally. iCloud unavailable → stay held.
6. Submit, flagged `reconstructed`/`estimated` as now. Push the final `state`.

**Same play reconstructed on two devices:** the candidate UUID hashes (catalog ID, estimated start second) (`CatchUpPlanner.identity`), and both devices derive the start from the same synced `lastPlayedDate`, so they usually produce the **same** UUID and the claim decides. The start can differ by a second (whole-second rounding of `lastPlayedDate − duration`, durations from different APIs), so the claim must also treat "same catalog ID, start within a few seconds, already claimed" as lost. Test this with the fake store.

### 9.5 Other scrobblers: the server check
Optional setting: a ListenBrainz username to check against (read-only, public API, **no token**). Anything that reaches that account counts, whichever client sent it, so nothing here is specific to one setup.
- **Fetch** the account's listens around the candidate: `[start − duration − slack, start + duration + slack]`, slack ≈ 60 s. (`GET /1/user/<name>/listens` takes `min_ts` *or* `max_ts`; page with one of them.) `ListenBrainzSubmitter.recentListens` already does this call.
- **Covered** if a server listen matches by **ISRC**, or by **catalog ID** taken from an `https://music.apple.com/song/<id>` `origin_url`, or by MusicBrainz recording ID when both sides have one. **Never by title or artist**: the owner's transformer rewrites text (rule 2's spirit, and FINDINGS).
- **One-to-one:** each server listen covers at most one candidate. Five counted repeats and two server listens leave three candidates.
- **Canary (fail closed):** before trusting "not covered", confirm that this account's read path works: a Melodiniq listen submitted more than *H* ago is visible on the server (same ISRC and `listened_at`). If not (forwarding broken, server down, wrong username, rate-limited), every candidate stays held. A broken check must never turn into duplicates.
- **No ISRC** on the candidate: not checkable, so it goes to review.
- **No account configured:** a second setting, "Another app also scrobbles this account", sends every candidate to review instead of auto-submitting. Without either setting, catch-up behaves as built (opt-in, off by default).

### 9.6 How safe this is, honestly
- **Melodiniq vs Melodiniq:** strong. Shared listens and a conditional-save claim are deterministic. The residual case is a device offline for a long time with unsynced live listens; watermarks and the hold cover it.
- **Melodiniq vs another scrobbler:** good on this setup, with conditions. It needs the other scrobbler's listen to reach ListenBrainz within the hold, to carry an ISRC (the owner's wrapper does: 1 of 1 checked), and the read path to work (the canary covers that).
- **Which way it errs:** a wrong "covered" silently loses a real HomePod play; a wrong "not covered" creates a duplicate. The design leans towards losing over duplicating (exact IDs, one-to-one matching, fail closed, review instead of guessing), in line with "never present an estimate as exact".
- **Not solvable here:** a play that nothing scrobbled and that did not raise a play count (a non-library song on a HomePod). Recently-played corroboration (not built) is the only signal for those.

### 9.7 Order of work
1. **Server check first, without CloudKit** (`Pipeline`, portable). It already makes single-device catch-up safe against the wrapper. Tests from recorded ListenBrainz JSON (scrub titles). Settings strings in `Localizable.strings` (rule 4).
2. `ListenSyncStore`, `FakeSyncStore`, merge, hold and claim logic, with tests (including the "start off by one second" claim race).
3. `CloudKitSyncStore`. Create the record types in the Development schema, then deploy to Production (**rule 9: disclose before doing it**; additive only). Mac round trip, then restore after a fresh install.
4. iPhone on the same store; two-device verification (§5 step 5: races, Mac asleep for days, iPhone offline, force-quit).
5. Then the owner decides whether catch-up becomes on by default.

### 9.8 Open questions
- *H* (minimum hold) and slack: measure Multi-Scrobbler → ListenBrainz forwarding delay over a few days.
- Should the wrapper put `origin_url = https://music.apple.com/song/<id>` in its scrobbles? Optional; it adds the catalog ID as a second key and keeps it on the server.
- Do Multi-Scrobbler or ListenBrainz drop an identical `(track, listened_at)`? (§7, still UNKNOWN.)
- ListenBrainz rate limits for this read pattern (LIKELY fine at a few reads per catch-up run; respect its rate-limit headers).
- Review UI for held candidates: what the owner sees and approves.
