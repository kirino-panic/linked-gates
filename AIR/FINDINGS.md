# Findings (macOS 27.0 / 26A428)

> **A chronological log.** Entries are kept as written, so a later entry can overturn an earlier one; the current state lives in [docs/](docs/). Section numbers cited in older entries may have moved.
>
> **"The brief"** in this log means the original task brief that started the project (an exploration spike with three hard requirements: exact ISRCs, real-time play-time tracking, correct repeat handling). It was removed from the tree; it is preserved in git history: `git show 25554d9:AIR/BRIEF.md`.

> **Renamed and moved (2026-11-27).** The project is now Linked Gate AIR; names, keys and paths below use the current ones. Entries about the iPhone app,
> catch-up and CloudKit describe work that is shelved (decision 35); the design docs they cite (`docs/CROSS_DEVICE.md`, `docs/PORTABILITY.md`) are on the `ios-shelved` branch.

## Environment
- mediaremote-adapter (upstream, built with clang, arm64): `test` exits 0 → works on macOS 27.
- Adapter `stream` reports **all** apps' now-playing (seen: Spotify, Safari/WebKit). Must filter `bundleIdentifier == "com.apple.Music"`.

## Scenario 2 — streamed song (log: `logs/2026-09-29T02-27-20.038Z-02-streamed-not-in-library.jsonl`)
**Contradicts brief:** `com.apple.Music.playerInfo` has NO `Store URL` and NO `PersistentID`:
```
"userInfo": {"Album":"Album L","Artist":"Artist D","Composer":"Composer B","Genre":"Electronic",
             "Name":"Song C","Player State":"Playing","Total Time":239000}
```
**But the adapter carries the catalog ID:** `uniqueIdentifier` in the Music.app payload:
```
"bundleIdentifier":"com.apple.Music","contentItemIdentifier":"41529::23902",
"uniqueIdentifier":5793510379,"title":"Song C","duration":239,...
```
Verified via public `https://itunes.apple.com/lookup?id=5793510379&country=us`:
trackId 5793510379 = Artist D – Song C (album 1892422364).
`contentItemIdentifier` "41529::23902" looks like a local library id pair (meaning unverified).

Confirmed by user: this track was NOT in the library, so the ID is present for non-library streamed tracks.
Other notes: playerInfo fires twice per state change; adapter's first payload after track change arrives with `playbackRate:0`, then diffs (duration, playbackRate:1).

## Scenario 1 — library song added from Apple Music (log: `logs/2026-09-29T02-29-09.800Z-01-library-song.jsonl`)
playerInfo now has library keys but still NO `Store URL`:
```
"userInfo": {"Album":"Album K","Artist":"Artist J","Genre":"Rock",
  "Library PersistentID":-7177090112736685568,"PersistentID":8560683587054875254,
  "Name":"Song P","Player State":"Playing","Total Time":275000}
```
Adapter:
```
"contentItemIdentifier":"54794::23840","uniqueIdentifier":8560683587054875254,"title":"Song P","totalTrackCount":1
```
**Key finding:** for a library track, adapter `uniqueIdentifier` == playerInfo `PersistentID` (a library ID), NOT the catalog ID.
For the non-library streamed track (scenario 2), `uniqueIdentifier` was the catalog song ID (5793510379).
Catalog search shows this song exists (Artist J – Song P, trackId 1474354201, album 1630061089), so the catalog ID is
*not* exposed for library tracks by either source seen so far.

Implication: catalog ID is available only for tracks not in the library. Library tracks need another route
(candidates: ISRC/ID from Music.app via AppleScript/ScriptingBridge e.g. `database ID`, `store ID`-like properties; catalog search by
title/artist/album/duration; the `contentItemIdentifier` pair). Needs investigation.

## AppleScript / local-library probe (library song "Song P")
`tell application "Music" to get properties of current track` → class `shared track`, cloud status `subscription`,
kind "Apple Music AAC audio file". Properties: id 20327, database ID 11219, persistent ID 6D70979596EAFF73, name/artist/album,
duration 275.615, year, release date, played count, favorited, etc. **No store/catalog ID, no ISRC.**
- `sdef` for Music.app: no store/catalog/adam property; only `URL track.address` (streams).
- `contentItemIdentifier` "54794::23840" matches neither `id` (20327) nor `database ID` (11219): meaning still unknown.
- `Library.musicdb` (`hfma` header) does not contain the known catalog ID 1474354201 in ascii/u32/u64 → likely encrypted/compressed; not a viable route.
- multi-scrobbler PR #725: Apple's server API maps library-songs → catalog via `playParams.catalogId`
  (needs user token); ISRC then via `/catalog/{sf}/songs/{catalogId}`. Not a local route.

Conclusion so far: no local, exact catalog ID for library tracks. Streamed non-library tracks DO expose it (adapter `uniqueIdentifier`).

## Decision note
User is okay with requiring a MusicKit user-token login flow later (for library-track catalog IDs via `playParams.catalogId`).
Developer-account enrollment still pending; scenarios 3–9 proceed independently of the ISRC route.

## Scenario 5 — repeat-one, two loops (log: `logs/2026-09-29T02-34-40.681Z-05-repeat-one.jsonl`)
Track: "Song O", duration 50.814s, library track (uniqueIdentifier = library id).
- **`playerInfo` does NOT re-fire on loop.** Last playerInfo is at start (02:34:48); nothing at either loop point.
- **Adapter emits a diff at each loop point:** `elapsedTime` resets to ~0.01 with a new `timestamp`, and
  **`contentItemIdentifier` gains a loop counter in its middle field**:
```
start  (02:34:46.704) "contentItemIdentifier":"63660::22869"
loop 1 (02:35:38.238) diff {"contentItemIdentifier":"63660:1:22869","elapsedTime":0.0171,"timestamp":"2026-09-29T02:35:38Z","queueIndex":null,"totalQueueCount":null}
loop 2 (02:36:28.997) diff {"contentItemIdentifier":"63660:2:22869","elapsedTime":0.0104,"timestamp":"2026-09-29T02:36:28Z"}
```
  Loop spacing 50.76s ≈ duration (50.814). The diff's *arrival time* is within ~0.05s of the loop boundary (the payload `timestamp` field itself is whole-second: `...:38Z`), so use receipt time, or `timestamp - elapsedTime`, for `listened_at`.
- Adapter payload has **no `repeatMode` / `shuffleMode` key** here (contradicts brief's "useful keys").
- No `playbackRate` change and no `playing` change at the loop point.
- Implication: repeat-one is detectable with no position math — new `contentItemIdentifier` (counter increments) + elapsedTime reset,
  and a `listened_at` for the new loop = the diff's `timestamp`. To be checked against scenario 6 (seek) and 9 (queued twice).

## Scenario 6 — seek near end, then back to 0:00 (repeat off)
Two runs. Run 1 (`02-37-46`) was aborted by the user: the track played to its natural end and the queue advanced — but that gives a useful
natural-end/track-advance sample (below). Run 2 (`02-38-34`) is the clean seek run.

**Run 2** ("Song O", duration 50.814, contentItemIdentifier `43848::79586`):
```
02:38:39.527 D {"playbackRate":1,"timestamp":"...:39Z"}            playing normally
02:38:54.691 D {"elapsedTime":43.785,"timestamp":"...:54Z"}         seek forward: elapsedTime jumps, ~15s after start; no rate/playing change
02:38:59.286 D {"elapsedTime":0,"timestamp":"...:59Z"}              seek back to 0: elapsedTime exactly 0
```
- **Seek = a diff containing only `elapsedTime`+`timestamp`.** No `contentItemIdentifier` change, no playerInfo event.
- **Repeat-one loop (scenario 5) = the same diff plus a `contentItemIdentifier` loop-counter bump** (`63660::…` → `63660:1:…`) and elapsedTime ≈ 0.01 (not exactly 0).
- **So seek-to-0 and natural repeat ARE distinguishable** in this data: counter bump ⇒ repeat; bare elapsedTime jump ⇒ seek.
  Corroboration: a repeat is preceded by playback to the end (no forward jump); the seek case shows a jump first.
  Caveat: a single sample each; wants a second seek-to-0 sample and repeat with different tracks before relying on the counter.
- **Adapter emits no periodic position updates during steady playback.** Position must be extrapolated: `elapsedTime + (now - timestamp) * playbackRate`.

**Run 1 — natural end + auto-advance (repeat off):**
```
02:38:17.180 D {"elapsedTime":50.985,"playbackRate":0,"timestamp":"...:17Z"}     end of track: rate→0, elapsedTime ≈ duration
02:38:17.180 F {"contentItemIdentifier":"66318::70373","title":"Song E","elapsedTime":2e-06,"playbackRate":0,"playing":true,...}  full payload for next track
02:38:17.201 D {"playbackRate":1,...}
02:38:17.217 playerInfo {"Name":"Song E","Player State":"Playing","Total Time":50816}
```
Track change = full (non-diff) payload with new `contentItemIdentifier` and `title`; preceded by a rate→0 diff at the old track's end.
(`mark "\u001b[3~"` in run 1 is a stray Delete keypress, ignore.)

Decision to make (for the tracker): a seek back to 0 is NOT counted as a new listen by default; we only start a new listen on the repeat signal.

## Scenario 7 — pause 30s, resume (log: `logs/2026-09-29T02-41-03.045Z-07-pause-resume.jsonl`)
Track "Song F", duration 228.727s.
```
02:41:07.071 F  new track, elapsedTime 0, playbackRate 0, playing false          (track change, full payload)
02:41:07.076 D  {"playing":true}                                                  (playerInfo "Playing" at 07.120)
02:41:18.112 D  {"playbackRate":1,"timestamp":"...:18Z"}                          <-- audio actually starts ~11s later
02:41:25.159 D  {"playing":false}                                                 (playerInfo Paused at 25.241)
02:41:25.294 D  {"elapsedTime":7.0509,"playbackRate":0,"timestamp":"...:25Z"}     (18.1 → 25.2 = 7.05s ✓)
   ... 30s pause ...
02:41:57.676 D  {"playing":true}                                                  (playerInfo Playing at 57.670)
02:41:57.735 D  {"elapsedTime":7.0511,"playbackRate":1,"timestamp":"...:57Z"}     elapsedTime unchanged across pause ✓
```
- **Pause** = `playing:false` diff, then a diff with the frozen `elapsedTime`, `playbackRate:0`. **Resume** = `playing:true`, then `elapsedTime` (same value) + `playbackRate:1`.
  Elapsed time is not advanced by the pause. `playerInfo` mirrors it with `Paused`/`Playing` and carries no position.
- **`playing:true` is not "audio is playing".** After the track change, `playing` was true for ~11s while `playbackRate` stayed 0 (buffering/loading a streamed track?).
  Tracker must key on `playbackRate > 0`, not `playing`, and `listened_at` = when rate first became > 0 (minus elapsedTime), not the track-change time. Using the track-change time would have been ~11s early.
- Pause/resume fires two `playerInfo` events in quick succession (a redundant same-state event, then the new state).

## Scenario 8 — skip after ~10s (log: `logs/2026-09-29T02-43-18.584Z-08-skip-after-10s.jsonl`; user forgot the mark, not needed)
"Song B" (51.4s) started 02:43:21.9 (rate→1); skipped at ~02:43:34.2:
```
02:43:34.201 D {"elapsedTime":12.268,"playbackRate":0,"timestamp":"...:34Z"}         old track's final position, rate→0
02:43:34.202 F {"contentItemIdentifier":"86234::88483","title":"Song K","duration":147.544,"elapsedTime":0,"playbackRate":0,"playing":true}
02:43:34.271 playerInfo {"Name":"Song K","Player State":"Playing","Total Time":147544}
02:43:34.284 D {"elapsedTime":1e-06,"playbackRate":1,"timestamp":"...:34Z"}          new track playing within ~80ms
```
- **Skip is clean:** a `rate 0` diff carrying the old track's final `elapsedTime` (12.27 = exact played position), then a full payload for the new track ~1ms later.
  Same shape as natural end (scenario 6 run 1) except there `elapsedTime ≈ duration`. So the closing diff always tells us how far the old track got.
- **No `Stopped` playerInfo on skip.** `Stopped` → `Playing` only appeared when playback began from a stopped state (app idle → first track). A skip goes straight to `Playing` for the new track.
- New track's `contentItemIdentifier` middle field is empty (`86234::88483`), i.e. loop counter absent until a loop occurs.
- Also seen at logger start: a paused track mid-playback ("Song F", elapsedTime 85.11, rate 0). Logger attaching mid-track yields a full payload with the true position — good for "start mid-track, credit only observed time".
- Buffering delay varies: 0.8s here vs ~11s in scenario 7 ("Song F", first play).

## Scenario 9 — same song queued twice, repeat off (log: `logs/2026-09-29T02-46-05.743Z-09-queued-twice.jsonl`; no marks pressed)
"Song B" (51.406s), first copy `71878::88622`, second copy queued immediately after:
```
02:46:09.249 D {"playbackRate":1,"timestamp":"...:09Z"}                       copy 1 starts playing
02:47:00.637 D {"elapsedTime":51.365,"playbackRate":0,"timestamp":"...:00Z"}   copy 1 ends: rate→0, elapsedTime ≈ duration
02:47:00.638 D {"contentItemIdentifier":"CFSH6ct3v2P::88686","elapsedTime":0.0212,"playbackRate":1,"timestamp":"...:00Z"}   copy 2 starts (a DIFF, not a full payload)
02:47:00.687 playerInfo {"Name":"Song B","Player State":"Playing","Total Time":51406}
```
Compare with repeat-one loop (scenario 5):
| | repeat-one loop | queued twice |
|---|---|---|
| `playerInfo` fires | **no** | **yes** (`Playing`, same Name) |
| closing `rate 0` diff with elapsedTime ≈ duration | **no** | **yes** |
| `contentItemIdentifier` | `A::B` → `A:1:B` (loop counter) | `A::B` → `A+C::D` (new ids joined with `+`) |
| payload shape | diff | **diff** (same title ⇒ no full payload) |
| `playbackRate` after | unchanged (1) | 0 then 1 in the next diff |
- **Queued-twice is distinguishable from repeat-one**, and from a seek, three ways. Two natural signals: `playerInfo` re-fires; a `rate→0` closing diff precedes it.
- **A track change of the same song does NOT arrive as a full payload.** The tracker cannot detect track change by title (or by a full-payload marker):
  it must treat *any* `contentItemIdentifier` change (or `rate→0` at ≈duration followed by elapsedTime≈0) as a boundary.
- `contentItemIdentifier` format: `<queueA>[:<loopN> | +<queueC>]:<itemB>`. Only the loop-counter form (`A:N:B`) means repeat-one; treat parsing as best-effort and fall back to elapsedTime-reset heuristics (last ~5s → first ~3s, no seek) as in the brief.
- Sample sizes are 1 per case; a second sample of each (and repeat-one on a *streamed* track) would firm up the `contentItemIdentifier` conclusions.

## Scenarios 3 (local file) and 4 (radio) — not run
User has no need for them. Not tested; behaviour unknown. Policy for now: submit only when Music.app is the source and we can obtain a catalog ID; otherwise skip.
Open detail relevant to that policy: how to tell a catalog `uniqueIdentifier` (streamed: 5793510379, positive ~10 digits) from a library persistent ID
(library tracks: 8560683587054875254, -7950328390530004281, i.e. 19-digit signed 64-bit). Magnitude looks like a usable discriminator, but only 1 catalog sample so far — verify with more streamed tracks.

## Phase 3 — tracker design decisions (code: `Sources/Tracker/`, tests: `Tests/TrackerTests/`)
- **Two layers.** `AdapterNormalizer` (adapter stream → `PlaybackEvent`s; filters to `com.apple.Music`, merges diffs, keeps a position anchor)
  and `PlaybackTracker` (pure state machine, events → `playingNow` / `listen`). `LogReplay` drives both from a JSONL log; `dry-run` prints the payloads.
- **Ticks.** The adapter sends no periodic position updates, so the brief's "gaps > 10s don't count" needs a heartbeat: the driver calls
  `normalizer.tick(now)` about once a second while playing (extrapolated position, clamped to duration). Replay synthesizes these at 1s.
  Anything > 10s between observations (sleep, stalled process) is not credited.
- **Repeat detection precedence.** (1) If `contentItemIdentifier` parses as `queue:loop:item`, the loop counter is authoritative:
  bump ⇒ `trackChanged(.repeatLoop)`; an elapsedTime jump without a bump ⇒ `seek` (even when the seek lands in the last 5s → first 3s window,
  which is exactly what happened in scenario 6). (2) If the identifier isn't parseable, fall back to the brief's rule (tail 5s → head 3s, no seek ⇒ new listen).
- **Seek policy (decision):** a seek, including back to 0:00, never starts a new listen; played time just continues accumulating, and one instance yields at most one listen.
  (Scenario 6 run 2: seeks forward and back, ~31s actually played on a 50.8s track ⇒ exactly one listen.)
- **`playing_now`** is emitted at the first `playbackRate > 0` of an instance, not on track change (scenario 7: 11s buffering).
- **`listened_at`** = time of first play minus position then (≈ playback start). Mid-track attach gets an estimated start; only observed time is credited.
- **`listen`** fires once at min(duration/2, 240s) of played time, using the latest duration (the adapter refines e.g. 50 → 50.814 after start).
- **Catalog vs library ID** is currently a magnitude heuristic (`0 < id < 10^12` ⇒ catalog). Based on 1 catalog sample; revisit.
- Tests: 27 passing — 8 replaying real logs (01, 02, 05, 06a, 06b, 07, 08, 09), the rest synthetic. Not yet covered: repeat-one on a streamed track, radio/local files (scenarios 3, 4).
- `dry-run` takes `--isrc <catalogID>=<ISRC>` to stand in for the Phase 2 resolver; ISRCs shown in any sample output are placeholders.

## Phase 2 — ISRC resolver (code: `Sources/ISRCResolver/`, tests: `Tests/ISRCResolverTests/`)
- `ISRCResolver.resolveISRC(catalogID) async throws -> String?` — `GET /v1/catalog/{storefront}/songs/{id}` → `data[0].attributes.isrc`.
- Developer token: ES256 JWT (CryptoKit, no dependencies), `kid`=key ID, `iss`=team ID, 12h lifetime, regenerated when <1h remains.
- SQLite cache (`catalog_isrc(catalog_id, isrc, fetched_at)`): found ISRC cached permanently; 404 / no-ISRC cached as NULL for 24h; auth, rate-limit, 5xx and network errors are never cached.
- Config from env only, `LGAIR_AM_` prefix first then `APPLE_MUSIC_`: `KEY_PATH`, `KEY_ID`, `TEAM_ID`, optional `STOREFRONT` (default `us`), `CACHE_PATH`.
  `.gitignore` covers `*.p8`, `*.token`, `.env`; the cache lives under ~/Library/Application Support, outside the repo.
- Tests (10): JWT shape + signature verification with a throwaway key, request URL/header, permanent cache, negative-cache TTL, error mapping (401/429+Retry-After/5xx/malformed),
  cache persistence across instances, missing-env reporting. All against a stub transport — no network or real key in tests.
- **Verified live (2026-10-07):** `resolve-isrc 5793510379 1474354201` → `USQE92600061` (Artist D – Song C, 2026 release) and `JPU902202007` (Artist J – Song P, 2022 single). Both ISRC year codes match the releases. Tools: `resolve-isrc <id>... | --from-log <log>` and `dry-run --resolve <log>`.

## Live driver (`air-live`, dry-run only)
- `ScrobbleEngine` (Tracker target) = normalizer + tracker; shared by `LogReplay` (tests, `dry-run`) and the live driver, so one code path. All 27 replay tests unchanged after the refactor.
- `air-live [--resolve] [--events] [--no-record]`: runs the adapter `test` self-test, spawns `stream --no-artwork` (restarts after exit), 1s tick timer, prints exact ListenBrainz JSON, optional live ISRC lookup.
  Records each adapter line to `logs/<time>-live.jsonl` in the spike-logger schema → any live session can be replayed with `dry-run` or turned into a fixture.
- No AppleScript fallback yet: if the adapter self-test fails the driver exits with a message.

## Live session 2026-10-07 (log: `logs/2026-10-07T17-33-53.767Z-live.jsonl`, 39 adapter lines, ~30 min)
Replayed through `dry-run`: 5 `playing_now`-only skips/short plays, 3 `single`s (112.0s of 222s, 116.0s of 231s, 91.0s of 180s — each right at ½ duration), correct `listened_at`s.
**Surprise: catalog ID available for a track that was library-only in scenario 1.** "Song P" (Artist J) now has `uniqueIdentifier` = **1474354201**
(the catalog ID found via search earlier; ISRC `JPU902202007` verified), whereas in scenario 1 it was the library persistent ID `8560683587054875254`.
Seven of eight tracks in this session carried catalog IDs; the eighth ("Song L", Artist L) carried a persistent ID (`-7879859139005755270`), likely a local/uploaded file.
All catalog-ID tracks shared one queue prefix (`33184::…`); SAME LA had its own (`98682::…`).
Hypothesis (unverified): `uniqueIdentifier` is the catalog ID whenever the item is played from a catalog context (playlist / album / search / queue of Apple Music items)
and the library persistent ID when played from a library context. Needs the user to say how these were played, and a controlled A/B of the same song from both contexts.
User confirmation: most of that session was played from the **Home tab → "Heavy Rotation" mix**, a catalog (non-library) context. Supports the hypothesis:
catalog-context playback ⇒ catalog ID in `uniqueIdentifier`. Scenario 1 (library context) ⇒ persistent ID. Still to confirm: same song, both contexts, back to back (scenario 10).

## Scenario 10 — same song, library context vs catalog context (log: `logs/2026-10-07T18-27-14.165Z-10-library-vs-catalog-context.jsonl`; fixture `10-library-vs-catalog`)
"Song P", played from Library → Songs, then from a catalog context. **Hypothesis confirmed.**
```
18:27:24.448 F contentItemIdentifier "29494::33472"  uniqueIdentifier -7962538808033125492   (library context)
             playerInfo {"Library PersistentID":-7177090112736685568,"PersistentID":-7962538808033125492,"Name":"Song P"}
18:27:47.665 F contentItemIdentifier "82312::33504"  uniqueIdentifier 1474354201              (catalog context)
             playerInfo {"Name":"Song P","Player State":"Playing"}   <-- no PersistentID, no Library PersistentID, no Store URL
```
- Library context: `uniqueIdentifier` == playerInfo `PersistentID` (library track id). Catalog context: `uniqueIdentifier` = catalog song ID, and playerInfo carries **no IDs at all**.
- The track-level `PersistentID` is **not stable** across reads (scenario 1: 8560683587054875254; here: -7962538808033125492) — matches the brief's caveat — but `Library PersistentID`
  (the library itself) is stable (-7177090112736685568 both times). So a local-ID → catalog-ID cache keyed on track `PersistentID` would not work.
- Rule: **catalog ID ⇔ played from a catalog context** (Home, Heavy Rotation, playlists/albums from search, etc.); **library view ⇒ local ID only**.

## Decision: library tracks resolved via Apple Music login (user token), no catalog search fallback
User does not trust text search; library-view plays will be resolved through the Apple Music API with a Music User Token. Search is explicitly out.
Open problem found while designing it: Music.app's local `PersistentID` is not an API library-song ID (`i.xxxx`), so there may be no direct ID join;
`air-probe` exists to find out what keys the API actually exposes (`/v1/me/library/songs?include=catalog`, `/v1/me/recent/played/tracks`)
before any matching logic is written.
Code: `Sources/MusicUser/` — `air-auth` (MusicKit JS sign-in on a loopback-only page, per-run nonce + Host/Origin checks, token → Keychain `linkedgates.air.musickit`),
`AppleMusicUserAPI` (dev token + `Music-User-Token`, paging), `air-probe` (read-only, dumps raw JSON under `logs/probe/`, gitignored). 13 tests.

## Probe 1: recently-played (user-supplied excerpt, 2026-10-07)
`/v1/me/recent/played/tracks?types=songs,library-songs` returns two kinds of entries:
- catalog-context plays → `songs`, `id` = catalog ID, `attributes.isrc` present;
- library-view plays → `library-songs`, `id` = `i.xxxx`, `attributes.playParams.catalogId` = catalog ID, **no ISRC** (needs a catalog lookup, which `ISRCResolver` already does).
Scenario-10 A/B is visible in the history: Song P appears as a `songs` entry (catalog play) and as a `library-songs` entry (library play), both → catalog 1474354201.
"Song L" (Artist L), which looked local (persistent ID only), is a `library-songs` entry with catalogId 1872819109 → it is NOT local; its ISRC is recoverable.
Unknown: history latency (when after a play starts / passes ½ does the entry appear?) → `air-probe --watch`.
Caveat for the design: the join between "what's playing now" and a history entry is still by metadata + recency (both Apple data, same play event), not by a shared ID. Pending: library-songs listing key inventory (is there any local-ID field?).

## Probe 2: library listing (user-supplied, 2026-10-07): there is NO direct ID join
`/v1/me/library/songs?include=catalog` (first 2000 of a larger library): attribute keys = hasLyrics, trackNumber, albumName, genreNames, artistName, durationInMillis, name, discNumber, artwork, playParams, releaseDate, contentRating;
playParams keys = isLibrary, kind, reporting, id (`i.xxxx`), reportingId, catalogId. 1976/2000 have `catalogId`; 1932/2000 have the ISRC inline via `relationships.catalog`.
**No field links an API library song to anything Music.app reports locally** (local PersistentID / uniqueIdentifier / contentItemIdentifier). So the library-view case needs a metadata join; there is no way around that.
Chosen approach (replaces history-matching and catalog search): `LibraryIndex` — look the playing track up *within the user's own library* by normalized title + artist (+ album, + duration ±1.5s when known);
answer only if every fitting entry points to the same `catalogId`; otherwise refuse (ambiguous / not catalog-linked / not found) and submit without ISRC. No catalog search.
Validation tooling: `air-probe --index` (full library, self-join statistics: for every library song, is the join unambiguous and correct?) and `--match-log <log>` (join the library-context tracks in a log).

## Probe 3: full-library self-join (user-supplied, 2026-10-07)
`air-probe --match-log …`: **4561 library songs** (46 pages after a transient 500 was retried), 4502 catalog-linked, 4380 with ISRC inline.
Self-join (every library song matched on normalized title + artist + album + duration ±1.5s): **4500 unambiguous and correct (98.7%)**, 2 ambiguous, 59 not catalog-linked (1.3%), 0 not found.
Library-context log 01: "Artist J – Song P" → catalog 1474354201, ISRC `JPU902202007` (matches the independent API lookup).
`/v1/me/recent/played/tracks` items carry no timestamp/played-at field (keys: attributes{albumName, artistName, durationInMillis, isrc, name, playParams{catalogId,id,…}, …}, href, id, type) → history can supply IDs but cannot time or establish a listen.

## Architecture direction (user proposal, 2026-10-07)
Hold scrobbles until an ISRC is attached (ListenBrainz/last.fm accept delayed submissions with the original `listened_at`) and keep a persistent cache of known matches.
Layers (most exact first): (1) adapter catalog ID → ISRC resolver; (2) `LibraryIndex` unambiguous join; (3) recently-played history as a tiebreaker for ambiguous cases and confirmation;
persistent pending-listen queue + match cache in SQLite. History is not the primary source: no timestamps, and unknown behaviour for skips/repeats.

## Implemented: enrichment pipeline (`Sources/Pipeline/`)
Principle (user, 2026-10-07): the scrobbler is the source of truth for *what happened and when* (timing, repeats, skips); the Apple Music API only enriches *what the track is* (catalog ID, ISRC).
- `ListenResolver`: adapter catalog ID → ISRC resolver (exact) · else match cache · else `LibraryIndex` (refresh on miss, 15-minute grace for just-added songs) · ambiguous → recently-played tiebreak (only if exactly one candidate appears) · else unmatched. No catalog search.
- Outcomes: `resolved` | `unmatched(reason)` (definitive: noCatalogLink / ambiguous / notInLibrary / noISRC) | `retryLater` (transient: network, rate limit, auth, not signed in, grace period).
- `ScrobblePipeline`: tracker `listen`s go into a persistent SQLite queue with their real `listened_at`; `processDue()` resolves + submits; transient failures back off 30s → 2m → 10m → 1h (capped) and never fall through to "unmatched".
  `playing_now` is real-time and best-effort (ISRC only if it resolves immediately); never queued.
- **Toggle:** `--submit-unmatched=yes|no` / `LGAIR_SUBMIT_UNMATCHED` (default yes). Applies only to *definitive* unmatched listens; "no" marks them `skipped` (kept in the queue table for audit).
- State in `~/Library/Application Support/Linked Gate AIR/`: `pipeline.sqlite` (queue + `track_matches` cache), `library-index.json` (24h, ≥10 min between forced refreshes), `isrc.sqlite`.
- Submission is a dry-run printer (`DryRunSubmitter`); the real ListenBrainz client is not built yet.
- Tests: 17 pipeline tests (fakes for ISRC lookup, library, history, submitter, clock).

## First end-to-end live run with the pipeline (2026-10-07, log `logs/2026-10-07T19-11-53.975Z-live.jsonl`)
5 tracks, 4 listens, all `submitted (ISRC …)`; thresholds exact (97.9s of 195s, 92.3s of 184s, 113.3s of 225s, 65.2s of 130s); `listened_at` = real start.
Two of the five were library-view plays (local persistent IDs): "Yeah I Guess" and "Song L" → both resolved through `LibraryIndex` (2 rows in `track_matches`) with ISRCs consistent with the
earlier recently-played excerpt (US3R42653899; SAME LA → catalog 1872819109). The other three carried catalog IDs directly. Queue: 4 done, 0 pending/skipped.
Minor: `duration_ms` differs by ~20ms between `playing_now` (early adapter duration) and `single` (refined duration).

## ListenBrainz-compatible submitter (user's own server)
`ListenBrainzSubmitter` (`Sources/Pipeline/`): `POST {base}/1/submit-listens` with `Authorization: Token …`; base URL from `LGAIR_LB_URL` (accepts `https://host`, `…/`, `…/1`);
plain http refused unless loopback (the token is sent on every request). Token: `LGAIR_LB_TOKEN`, else Keychain `linkedgates.air.listenbrainz` (set via `air-auth listenbrainz`, input hidden, validated with `GET /1/validate-token`; a server without that endpoint is saved as unverified).
Error handling in the pipeline: 2xx done · 401/403 → reported loudly, retried on backoff, pass halted · 429 → pipeline-wide pause for `Retry-After` · 5xx/network → backoff 30s→1h · other 4xx (e.g. 400/422) → `failed` (kept in `pending_listens`, never retried, doesn't block others).
`air-live` is dry-run unless `--live` is passed. Tests: 26 pipeline (incl. 6 submitter, 3 error-reaction); 95 total across the package.

Plain-http servers (e.g. Tailscale): refused by default; allowed only for hosts named in `LGAIR_LB_ALLOW_HTTP_HOST` (comma-separated exact hosts; no auto-trust of `*.ts.net` or 100.64/10 — Funnel can expose a ts.net name publicly and 100.64/10 is also carrier-grade NAT space).
Alternative that needs no opt-in: `tailscale serve` gives the server an HTTPS URL with a real certificate. Note for the future app: App Transport Security will need an exception for such a host.

## Bug: duplicate submissions (found in live testing, fixed)
Listens #5 and #8 were each submitted twice, 16ms apart. Cause: actor reentrancy. `processDue` awaits (ISRC lookup, network submit) mid-pass, so a second call
(the 5-second timer overlapping the "threshold just crossed" call) re-entered, read the same still-`pending` row and sent it again.
Fix: (1) one pass at a time per process (a call arriving mid-pass requests a re-run, so nothing is lost); (2) atomic per-row claim (`state='sending'`, compare-and-set in SQLite) so two processes sharing a database can't both send it; a claim never finished (crash) expires after 5 minutes.
Tests (4, written first and confirmed failing with `["Streamed","Streamed"]` before the fix): concurrent passes, two pipelines on one database, listen queued mid-pass, abandoned claim recovery.
Duplicates already stored on the server are identical (same `listened_at` and track) and must be removed there if the server doesn't dedupe.

## Scenario 11 — repeat-one on a streamed, non-library song (log: `logs/2026-10-07T20-37-37.934Z-11-repeat-one-streamed.jsonl`; fixture `11-repeat-one-streamed`)
"Song A" (Artist G, catalog 8285934474, 121.2s), repeat-one, 3 loops. **Confirms the repeat-one signals hold for catalog-context tracks.**
```
20:37:52.365 F contentItemIdentifier "13072::16414"  uniqueIdentifier 8285934474
20:39:55.639 D "13072:1:16414" elapsedTime 0.0159     (no playerInfo)
20:41:56.834 D "13072:2:16414" elapsedTime 0.0109     (no playerInfo)
20:43:58.037 D "13072:3:16414" elapsedTime 0.0161     (no playerInfo)
```
Loop counter bumps, `playerInfo` silent, spacing 121.2s = duration. Tracker output: 4 `playing_now`, 3 `single` (each ~60.8s played, start times 121.2s apart). Last open assumption from Phase 1 is now verified.

## Step 1 of the app plan: engine extraction (2026-10-07)
Layers now: `PlaybackSource` (protocol, `AIRCore`) → `AIREngine` (actor: tracker + pipeline, publishes `EngineEvent`s) → `EngineModel` (`@Observable`, for SwiftUI) / CLI printer.
- `AdapterSource` (macOS only): owns the perl process (restart on exit, 2s delay), ordered line pipeline, `AdapterNormalizer`, 1s heartbeat, self-test, optional replayable recording. Missing adapter / failed self-test → `SourceStatus.unavailable` + a thrown `SourceError`.
- `EngineConfiguration` is plain dependency injection; `EnvironmentConfiguration` builds it from env vars + Keychain (CLI). The app will build it from Settings + Keychain.
- `air-live` is now a ~70-line shell around engine + source. Pipeline additions for the UI: `recentListens(limit:)`, `requeue(id:)` (retry failed/skipped).
- Other editions plug in by implementing `PlaybackSource` (Mac App Store: public APIs; iOS: MusicKit). Everything downstream is shared.
- **iOS compile check:** Tracker, ISRCResolver, MusicUser, Pipeline, AIRCore all cross-compile for iOS (`swift build --triple arm64-apple-ios18.0 --sdk iphoneos`, objects verified `platform IOS`). Platforms declared: macOS 15, iOS 18.
- Tests: 111 total (adds 12: engine with a fake source, retry-from-UI, observable model, and AdapterSource against a real child process: ordering of 100 lines, heartbeat, recording round-trip through LogReplay, restart, failed self-test, missing executable, stream shutdown).
- Environment note: `xcodebuild` is currently broken on this Mac (Xcode 27.0 reports CoreSimulator 1051.55 older than 1171.7 and a CoreDevice plug-in load failure). Likely fixed by `xcodebuild -runFirstLaunch`; needed before an Xcode app target can be built.

## Step 2: menu-bar app prototype (2026-10-07)
- **AIRUI** (portable SwiftUI): menu-bar popover (status header with queued/failed badges, now-playing card with a hand-drawn progress bar to the scrobble point, "Catalog ID" vs "Matching via library" chip, recent listens with Retry), History window (Table, filters, search, retry, copy Apple Music ID), Settings (General / Accounts), 4-step onboarding. System materials, semantic colours and SF Symbols only, so it follows appearance and accent colour.
- **Design review without Figma:** `swift run ui-preview ui-snapshots` renders every screen with sample data to PNG, light and dark, by hosting each view in an off-screen key NSWindow. Found and fixed from the renders: truncated empty-state text, onboarding background seam, footer text size, the Apple-logo SF Symbol (restricted by Apple's guidelines), and AppKit `ProgressView` losing its tint when captured (replaced by a custom capsule bar). Limitation: system toggles/buttons render in inactive colours in these captures.
- **App target** (`App/`, XcodeGen `project.yml`): LSUIElement menu-bar app; `AppController` builds the engine from Settings + Keychain, restarts it (debounced) when settings change, implements key import (`.p8` → Keychain, auto-fills Key ID from `AuthKey_<ID>.p8`), Apple Music sign-in (existing localhost MusicKit-JS flow, token verified with `/v1/me/storefront` before saving), ListenBrainz token save/test, launch at login (`SMAppService`).
- **Playback helper bundled:** `scripts/build-adapter.sh` builds it universal (arm64 + x86_64), the build phase copies it to `Contents/Resources/adapter` and re-signs. Verified: bundle signature valid, adapter self-test exits 0 from inside the bundle, streams live data. The app launches and shows its menu-bar icon.
- Not yet verified: the engine running inside the app end to end (needs the key imported through the UI), the real popover in the menu bar (verified via snapshots only), launch at login, Developer ID signing / notarization (does the perl loader still accept the helper when it is Developer-ID signed?).
- ATS: `NSAllowsArbitraryLoads` is set so user-chosen plain-http servers work; plain http is still refused in code unless that exact host is allowed. App Store review would want that justified (or `NSAllowsLocalNetworking` + HTTPS-only).
- Placeholders to replace: bundle ID `com.example.LinkedGateAIR`, no app icon yet.

## Editable strings (2026-10-07)
All user-facing text (118 strings) lives in one plain file: `Sources/AIRStrings/Resources/en.lproj/Localizable.strings`, grouped by screen, with an edit guide at the top. Keys are typed in `Str` (enum); `Strings` resolves them.
- Placeholders are positional (`%1$@`, `%1$d`) so wording can be reordered.
- **No-rebuild editing** *(removed 2026-10-26, decision 34: unused, and a stale copy hid new labels)*: a copy at `~/Library/Application Support/Linked Gate AIR/Localizable.strings` overrides the built-in text per key and is re-read when it changes (next redraw). Edits whose placeholders differ from the original (which could crash the formatter), unknown keys, and unparseable files are ignored and reported (`Strings.overrideProblems`, os log category `strings`).
- Preview wording without building the app: `swift run ui-preview out --strings my.strings`.
- Tests (11): file ⇄ enum key sync, no empty texts, every template formats safely, placeholder parsing, UTF-8, override apply/reject/reload/removal. They caught two reload bugs in the first draft.
- Covered: popover, history, settings, onboarding, app messages, playback-helper status. Not covered (still English in code): pipeline outcome details stored in the queue and shown as tooltips (`submitted (ISRC …)`, `will retry: …`), CLI output, sample data used by previews.
- All 26 design renders are byte-identical before and after the change, except the History table's timestamps.

## Native MusicKit access (no key shipped), 2026-10-07
Requirement (user): end users must never supply an Apple developer token or key. The `.p8` cannot ship in an app (extractable), so the shipping path is Apple's MusicKit framework, which attaches developer and user credentials to requests for an app whose identifier has the MusicKit service.
- `RequestAuthorizer` (ISRCResolver) makes the token step pluggable: `JWTAuthorizer` (signs from a `.p8`: developer/CLI mode) and `NativeAuthorizer` (adds nothing). `ISRCResolver` and `AppleMusicUserAPI` take an authorizer; the old initializers still work.
- `MusicKitBridge`: `MusicKitTransport` (an `HTTPTransport` over `MusicDataRequest`; on API errors it returns `error.originalResponse`, so status handling is unchanged) and `NativeAppleMusic` (authorization status/request, storefront).
- Settings: `AppleAccessMode` (`nativeMusicKit` | `developerKey`; default stays developerKey until native is verified), Accounts shows a single "Connect Apple Music…" row in native mode. `connectNativeAppleMusic()` requests access, then proves the credential path with a real catalog lookup (ISRC of 1474354201) before reporting success.
- MusicKit API surface verified in the macOS 27 SDK interface (`MusicDataRequest(urlRequest:)`, `response()`, `Error.status/originalResponse`, `MusicAuthorization.request()`); everything cross-compiles for iOS (ISRCResolver, MusicUser, MusicKitBridge, Strings, Pipeline, Core, **UI**).
- Signing: `App/Base.xcconfig` (defaults, ad-hoc) includes the untracked `App/Local.xcconfig` (bundle ID, team, automatic signing; see `Local.xcconfig.example`). `NSAppleMusicUsageDescription` added to Info.plist.
- **Unverified (needs a build signed with the user's team and an identifier that has the MusicKit service):** that the system vends a developer token to this app, and in particular for a Developer ID-signed, non-sandboxed build outside the App Store. This Mac currently has no code-signing identities. Fallbacks if direct distribution is refused: a small token-signing service, or an App Store build.

## First native-MusicKit probe on a signed build (2026-10-07)
Signed with team ABCDE12345 (Xcode auto-created an Apple Development certificate via `-allowProvisioningUpdates`), bundle ID `com.example.LinkedGateAIR`, hardened runtime, no embedded provisioning profile.
```
authorization before: .notDetermined      <- system sheet appeared (Info.plist usage string works)
authorization after:  .authorized
result: Access was granted, but a test lookup failed: .developerTokenRequestFailed
```
So user authorization works; **Apple did not issue a developer token to this app identity.** System logs hide the reason (`<private>`); no provisioning profile exists locally (Xcode created only the certificate).
Hypotheses, most likely first: (1) the MusicKit app service is not enabled on the identifier in the developer portal; (2) it is enabled but this build carries no provisioning profile/capability that proves it (a Mac app signed with a development certificate and no profile); (3) propagation delay after enabling; (4) Developer-ID/non-store builds are not eligible for token vending (unproven).
Re-run after any change: `scripts/probe-musickit.sh` (rebuilds, runs `Linked Gate AIR --probe-musickit`, prints the verdict).

### What "Media Library" in Xcode is (checked in Xcode's own files, 2026-10-07)
Xcode has no "MusicKit" capability. The "Media Library" row is the *privacy usage-description* entry for `NSAppleMusicUsageDescription` (DVTCorePlistStructDefs: "Privacy - Media Library Usage Description"); it writes an Info.plist string, not an entitlement. We already ship that string, which is why the authorization sheet worked. Xcode's cached copy of the portal capability list (211 entries) contains no MusicKit entry either: MusicKit is a portal **App Service** (identifier → App Services tab), configured only on Apple's side.
Observation: the dev-signed Mac build has no provisioning profile, so its signature carries only `get-task-allow`, with no `application-identifier` / `team-identifier` entitlements (those come from a profile). If MusicKit's token request identifies the app through those entitlements, a profile will be required (e.g. a manual Mac development profile for the identifier, or a profile-requiring capability). Untested; first confirm the App Service is enabled.
Note: `scripts/probe-musickit.sh` regenerates the Xcode project, so entitlements added through Xcode's UI are overwritten; put them in `App/project.yml` (`entitlements.properties`).

## Native MusicKit VERIFIED on a signed build (2026-10-07)
After MusicKit was enabled under the identifier's App Services (portal), the same probe that had failed with `.developerTokenRequestFailed` passed minutes later (propagation delay was the cause; the missing-profile hypothesis was wrong):
```
authorization: .authorized
catalog lookup via MusicKit: OK (an ISRC came back)
library songs (+catalog): OK            recently played: OK
playback helper (bundled, in the signed app): starting → running
```
Works for a **development-signed, non-sandboxed Mac app with no provisioning profile and no entitlements** (bundle `com.example.LinkedGateAIR`, team ABCDE12345). No key, token or Keychain item is needed for Apple Music in this mode.
- Default access mode is now `nativeMusicKit`. The app starts its engine on its own (`engine started (dryRun=false …)`) with nothing configured except Apple Music access.
- Bug found by launching normally: a Keychain permission prompt (items created by the CLI binary) silently blocked `start()`. Fixed: setup now reads only the Keychain items the mode needs (native: none for Apple; the ListenBrainz token only once a server URL is set). Items the app creates itself do not prompt; ones created by the CLI prompt once ("Always Allow").
- Still unverified: a **Developer ID**-signed (and notarized) build getting tokens, i.e. whether direct distribution works; the app submitting to a real server; scrobbling real playback end to end inside the app.

## Keychain password prompts (reported by user: "fifteen times"), fixed 2026-10-07
**Cause (from securityd logs and a keychain attribute dump, not guessed):** 40 prompts in 45 minutes. The Apple Music web-sign-in token item (`linkedgates.air.musickit`) had been created by the ad-hoc-signed CLI, and its ACL trusted *ten old builds by cdhash*; every rebuild of the app is a stranger to it. The app also (a) shared Keychain items with the CLI, (b) re-read secrets on every engine restart (every settings change restarts the engine), and (c) loaded secret data just to answer "is it saved?".
**Fix:**
- In native mode the app reads **no** Apple secrets. (First fix: setup reads only what the mode needs.)
- `UserTokenStore.exists()` is attribute-only (`kSecReturnAttributes`, no data) and never prompts; setup status uses it exclusively.
- `CachedUserTokenStore`: each secret costs at most one Keychain read per process.
- The app uses **its own** Keychain items, namespaced by bundle ID (`com.example.LinkedGateAIR.listenbrainz`, …); the CLI keeps `linkedgates.air.*`. An item the app creates is trusted by the app's later builds.
- Verified on the real Keychain across a real rebuild: build A created an item, build B (different binary) read it in 0.01s, **0 prompts** in the system log. 10 new tests (setup status never reads secret data in either mode; native mode touches no Apple secrets; server token untouched until a URL exists; 5 engine rebuilds read each secret once; dry run never reads the server token; separate namespaces; cache semantics; Keychain `exists()` is attribute-only).
Consequence: the app does not see tokens stored by the CLI. Enter the server token once in Settings (the app then owns it). CLI builds are ad-hoc signed, so the CLI itself still prompts after being rebuilt; use env vars (`LGAIR_LB_TOKEN`, `LGAIR_AM_USER_TOKEN`) for CLI use during development.

## Round of UI/product changes requested by the user (2026-10-07)
1. **History tabs spacing.** My earlier renders had no toolbar, so this was invisible to me. Rendering the real titled window showed the native segmented control sizing every segment to its widest label (cramped "Needs attention", loose "All"/"Queued") and a clipped search prompt. Replaced with `FilterTabs` (even padding, selected pill, light and dark checked); title hidden via `.windowToolbarStyle(.unified(showsTitle: false))`; search prompt shortened to "Search history".
2. **"Matching via library / Catalog ID" chip removed** (and its two strings).
3. **Icons removed from the menu-bar dropdown footer** (Open History / Settings… / Quit). Status icons on the recent rows were kept (they carry meaning); easy to remove too if that is what was meant.
4. **Album artwork.** It was never pulled: the UI always drew a placeholder and the playback helper was started with `--no-artwork`. The helper does deliver cover art (verified: a JPEG, ~340K base64, with a MIME type). Now: `AdapterSource(includeArtwork: true)` in the app (CLI stays off), `TrackInfo.artworkData` (in memory only, excluded from the persisted queue JSON), artwork that arrives after the title is announced as a `trackUpdated`, a new track never inherits the previous cover, and `ArtworkView` decodes once and caches. Verified by unit tests and a rendered cover; **not yet seen with real Music playback.**
5. **Dry run removed** from the app (setting, UI, strings). With no server configured the engine runs and listens wait in the queue (`NoServerSubmitter` fails them as transient); `retryPendingNow()` runs on every engine start, so adding a server sends the backlog immediately instead of after a backoff of up to an hour. The CLI keeps its dry-run printer.
6. **Developer-key / `.p8` entry removed** from the app: no key import, no manual sign-in, no mode picker; `Secrets` holds only the server token; `AppSettings` lost the key/team/storefront/mode/dry-run fields; storefront now comes from the Apple account. The JWT path stays only in the CLI.
7. **Strings pulled from Application Support.** 15 keys differed from the shipped file: 12 were genuine edits (merged into `en.lproj/Localizable.strings`); 3 (`onboarding.step1.body`, `app.setup.needsKey`, `onboarding.step3.body.needsKey`) were stale copies of text I had since rewritten, not edits, and were not merged. Two keys were renamed (`…needsKey` → `…needsAppleMusic`), 24 keys for removed features were deleted, and one sentence that still mentioned Dry Run was reworded. The Application Support file now equals the canonical one (previous version saved as `Localizable.strings.bak-<time>`).
Tests that hard-coded the old wording were rewritten to compare against the shipped file, so editing strings can no longer break them. Suite: all green.

### Status row ("Waiting for Activity") only when idle (2026-10-07)
The row reflected the playback helper's state, so "Waiting for Activity" showed even mid-song. Now: while a song is playing and the helper is healthy the row is hidden; it shows when nothing is playing (a paused song counts), always for real problems (starting / reconnecting / can't connect), and the failed/queued badges still appear on their own. Key renamed `popover.status.running` → `popover.status.waiting` (also in the Application Support copy). Verified by renders (playing, playing with badges, idle) and tests.

### History tabs, second attempt (2026-10-07): verify against the REAL window
The first fix was checked only in the off-screen harness, which renders a flat toolbar; the real app uses the glass toolbar that wraps every item in its own capsule, so the custom tabs ended up as a capsule inside a capsule with uneven padding. Lesson: for toolbar/window chrome, capture the actual window (`Linked Gate AIR --open-history`, then `screencapture -l <CGWindowID>`), not the harness.
Fix: the filter tabs are now a strip at the top of the content (not a toolbar item), with identical padding on every label; the redundant divider was removed. Search and Retry stay in the (native) toolbar. Verified on the real window.

### History tabs, third attempt: back to the native Liquid Glass segmented control (2026-10-07)
User wanted the original system tabs, just spaced properly. Root cause of the original cramped look: a forced `.frame(width: 300)` on a control whose segments are all as wide as the widest label. Now: native `.pickerStyle(.segmented)` in the toolbar (system glass, animation), `.fixedSize()`, and each label padded with an em space on both sides so the widest segment has room. Custom `FilterTabs` removed. Verified on the real window, active state.

## Developer ID check (2026-10-07): direct distribution WORKS for MusicKit
Archived a Release build and exported it with `method = developer-id` (`xcodebuild -exportArchive -allowProvisioningUpdates`; team type Individual, user is Account Holder). Xcode obtained a cloud-managed **Developer ID Application** signature: no local Developer ID identity appears in the Keychain.
- App: `Authority=Developer ID Application: … (ABCDE12345)`, hardened runtime (`flags=0x10000(runtime)`), secure timestamp; `codesign --verify --deep --strict` valid.
- **The nested playback helper (framework + test client under `Resources/adapter`) was re-signed with Developer ID by the export**, so no extra signing step is needed.
- Gatekeeper: `rejected, source=Unnotarized Developer ID`: expected before notarization (the locally built copy has no quarantine attribute, so it launches).
- **Probe on the Developer ID build:** authorization `.notDetermined → .authorized` (macOS asks again for a new signing identity), MusicKit catalog lookup returned an ISRC, library and recently-played OK, playback helper `starting → running`. **Apple vends MusicKit tokens to a Developer ID–signed, non-sandboxed Mac app. Direct distribution is viable.**
- Side effect: the Developer ID build is a different signing identity than the development build, so it is not trusted by the Keychain item the dev build created (server token); 2 Keychain prompts appeared when it started. Shipped users only ever have one signing identity (no prompts); on the developer's machine, answer "Always Allow" once for each build flavour.
- `scripts/release.sh`: archive → export → verify signatures (app and nested helper) → notarize → staple → Gatekeeper check → DMG. Verified up to the notarization step; **notarization itself not yet run** (since verified: see "Notarization VERIFIED" below) (needs credentials: `xcrun notarytool store-credentials lgair-notary`, an Apple ID app-specific password; stored in the Keychain, never in the repo).
- Bugs found in the script while testing it: `codesign -dv` needs `--verbose=2` to print the authority; `| grep -q` under `pipefail` fails spuriously (SIGPIPE), so output is captured first.

## Notarization VERIFIED (2026-10-07/08): the full direct-distribution path works
First submission of a new account took ~2 h in "In Progress" (id `ff18aa14…`, then **Accepted**); the DMG's submission was Accepted quickly. Results from `scripts/release.sh`:
- App: stapled, `stapler validate` ok, `spctl` → `accepted, source=Notarized Developer ID`. Simulated download (quarantine attribute on a copy of the DMG, mounted): the app inside is accepted by Gatekeeper, `codesign --verify --deep --strict` valid.
- DMG: notarized and stapled, **but not itself code-signed** (`spctl -t open` → "no usable signature"): signing a DMG needs a *local* Developer ID identity, and the cloud-managed export leaves none on the machine. The app inside is what Gatekeeper evaluates on first launch, so this works; options for a fully signed image: create a Developer ID Application certificate with a local key (Xcode → Settings → Accounts → Manage Certificates → +) and let the script sign the DMG, or ship a notarized zip.
- Found while verifying: the app reported version `1.0` because the generated Info.plist hard-coded it; fixed (`CFBundleShortVersionString = $(MARKETING_VERSION)`, `CFBundleVersion = $(CURRENT_PROJECT_VERSION)`; now 0.1.0 / 1). This release predates the bundled `THIRD_PARTY_NOTICES.md`; the next run includes it.
- `hdiutil create` prints a deprecation warning (`diskutil image create from` is its replacement); harmless today.

## iOS scrobbling: external evidence, cross-referenced (desk research, 2026-10-07)
Nothing here was tested on an iOS device. Sources are forum threads, vendor pages and blog posts; each line says how far it was checked.
Combines a desk-research pass, a user-supplied report ("iOS Scrobblers Deep Dive") and a check of that report's sources.
- **Live system-player notifications stop when the app is suspended.** `MPMusicPlayerController.systemMusicPlayer` + `NowPlayingItemDidChange` works in the foreground and briefly after; no entitlement or background mode keeps it alive; Apple DTS called background fetch "not a good general solution" ([thread 824511](https://developer.apple.com/forums/thread/824511)). Same finding in 2013 ([Loopwerk](https://www.loopwerk.io/articles/2013/mediaplayer-apples-worst-framework/), whose workaround was a silent AVPlayer track: battery drain, App Review risk).
- **MusicKit `SystemMusicPlayer` exposes only `currentEntry`** of the system queue ([thread 706231](https://developer.apple.com/forums/thread/706231), Apple engineer). Since iOS 12 a stop is reported only as a pause (`nowPlayingItem` stays set).
- **Recently played has no timestamps.** Matches our Probe 3 (line above: no played-at key). Requested since Dec 2021; Apple: "still investigating" (Jun 2022), nothing since ([thread 697528](https://developer.apple.com/forums/thread/697528)).
- **Recently played collapses a loop into one entry** (one 2021 report, no Apple reply: [thread 696318](https://developer.apple.com/forums/thread/696318)). Not tested here.
- **Recently played: `limit` ≤ 10 per request (400 above), paged with `offset`** ([thread 669720](https://developer.apple.com/forums/thread/669720), 2021). Depth: 50 in 2021 testing; an Aug 2026 report says responses shrank from ~200 to ~160 items. **Current depth UNKNOWN**: measure it.
- **Recently played changed around 2026-08-05/06** ([thread 841024](https://developer.apple.com/forums/thread/841024), several developers, no Apple reply): reports conflict (library plays missing for some, catalog plays for another, plays from catalog playlists saved to the library for a third). Workaround reported: `types=songs,library-songs` (we already send it: `Sources/Pipeline/UserProviders.swift`). Reported fixed, then "happening again" a week later. A second thread reports per-account gaps ([thread 845320](https://developer.apple.com/forums/thread/845320)). Consequence: history stays a tiebreaker/catch-up hint, never proof of a listen.
- **`MPMediaItem.playCount` / `lastPlayedDate`**: library items only; reported nil or not updated for streamed plays on iPhone ([thread 739587](https://developer.apple.com/forums/thread/739587), [Apple Community](https://discussions.apple.com/thread/254558942)). Eavescrob, which works from this data, documents: library ("My Music") songs only, counted only when played to the end, repeated plays all get the last-played time, iTunes sync can inject plays ([FAQ](https://wil.dog/eavescrob/)).
- **BGAppRefreshTask**: up to ~30 s, no guaranteed schedule, sometimes never granted (Apple engineers quoted by [Mert Bulan](https://mertbulan.com/programming/dont-rely-on-bgapprefreshtask-for-your-apps-business-logic)). Matches QuietScrob reviews (plays lost when refresh did not run, paused in Low Power Mode: [App Store](https://apps.apple.com/us/app/quietscrob-last-fm-scrobbler/id741599377)).
- **bijou.fm** (vendor page, [link](https://www.bijou.fm/apple-music-scrobbler)): live tracking while observable (30 s / half / 4 min rule), best-effort background, recent-played catch-up, library play-count deltas as confidence for repeats, dedup across sources and against recent Last.fm history; default auto-submits only "trusted" (live or library-verified) plays and holds non-library API detections for review; states no iOS scrobbler can guarantee complete background capture.
- **Marvis Pro: mechanism UNKNOWN.** No source describes it. "Reliable because it owns playback" is an inference (ours, and the user-supplied report's; the report cites Loopwerk 2013, which predates Marvis). A 2023 user post said it scrobbled only while open; background scrobbling was a paid add-on then ([Chorus](https://chorus.substack.com/p/liner-notes-may-21st-2023)).
- Corrections to the user-supplied report: the "~50 items" depth is from 2021; the Aug 2026 change is not simply "library songs dropped"; the Marvis claim is unsourced; Loopwerk says AVPlayer could not play cloud (iTunes Match) items, not "DRM". Its "your pipeline / Piper" section concerns teal.fm Piper, not this repo.

### Follow-up research: observation, Mac tandem, how other scrobblers do it (2026-10-07)
Three parallel desk-research passes; the load-bearing claims were re-checked by hand (marked "checked"). Still no device test.
- **The working technique for live background capture is a silent-audio keep-alive (checked, by reading source).** The open-source iOS scrobbler [memor](https://github.com/0xrpheus/memor):
  - observes `systemMusicPlayer` notifications;
  - declares `UIBackgroundModes` = `audio`, `processing`;
  - plays perpetual silence through an `AVAudioEngine` source node with `.playback` + `.mixWithOthers`;
  - restarts it on interruption end, media-services reset and engine configuration change.
  Its comment: iOS has "no API to wake a suspended app on system-player track changes", so this is "an accepted, documented tradeoff (battery / App Review)".
  Apple rejects audio background mode without audible content (guideline 2.5.4; [thread 685525](https://developer.apple.com/forums/thread/685525)); one project strips it from App Store builds ([koan #542](https://github.com/radiosilence/koan/pull/542)).
  Because the process stays alive, a 1 Hz position heartbeat becomes possible, so our tracker contract (and repeat detection by position wrap) can hold.
- **Marvis Pro.** The earlier "owns playback" hypothesis is mostly refuted.
  - **LIKELY drives the system player by default:** it requires the Music app, and its lock-screen Now Playing opens Music. A 2022 review shows a system-queue / app-queue option ([Barrowclift](https://barrowclift.me/articles/fourth-annual-ios-music-player-showcase/12)).
  - **Developer, 2021 (search-engine summary only, page 403):** Marvis "doesn't try to stay alive in background if there's no music playing"; open Marvis after starting playback; an iOS update stopped track-change notifications for songs on repeat.
  - **Checked (App Store version notes v9.4):** a "Bulk Scrobble" timestamp setting (first or last song; others "adjusted automatically") implies a catch-up path that synthesises times; plus start/end timestamp choice for live scrobbles.
  - **Most likely design: live observation kept alive during playback + after-the-fact catch-up.** Keep-alive mechanism UNKNOWN.
- **Scrobblie** (iOS 26+, App Store, developer Jacob Pang; [site](https://scrobblie.fm), [FAQ](https://scrobblie.fm/faq), [App Store](https://apps.apple.com/app/id6761430824), checked).
  - **Version notes:**
    - 1.3.7 added "Always-On Detection" (on by default); turning it off makes it "pause itself once your music stops" and catch up later.
    - 1.3.8: background detection "reacts immediately when music starts playing again"; less battery.
    - 1.3.9: catch-up times for non-library songs "are estimates based on track length"; real-time plays use exact times.
    - 1.4.2: catch-up via the Apple Music API by default, including other devices, with an "Only Scrobble Music from This Device" setting.
    - 1.3 / 1.4.1: repeat-play fixes.
  - **FAQ:** force-quit stops all background delivery; it uses only the Media Library permission for Apple Music.
  - **Also has:** Microphone Mode / Auto Match (ShazamKit, "keeps listening in the background", Pro).
  - **Privacy policy:** push tokens go through its backend "to support Live Activity updates and background scrobbling"; no location.
  - **Settings screen** (user screenshot, 2026-10-07):
    - Always-On "runs Apple Music detection continuously in the background for instant scrobbles and live updates".
    - With it off, plays "catch up periodically or when you reopen the app, but may be delayed and repeated plays can be missed"; "Microphone Mode is unaffected".
    - Apple Music Live Activities "require Always-On Detection".
    - Other settings: scrobble after N s or half the song, whichever first; "Scrobble Non-Library Songs"; "Pause Timeout" clears Now Playing after inactivity.
  - **User observations:**
    - No audible AirPods quality loss with Always-On. Consistent with output-only silent audio; holding the mic would switch Bluetooth to the low-quality call mode.
    - Microphone Mode. **Tested (user, 2026-10-07):**
      - started manually with the in-app Microphone Mode toggle, on a song playing from another device;
      - it **did require granting Scrobblie the microphone permission** (an earlier impression that it worked without it was wrong);
      - Control Center's mic-use indicator named **"Music Recognition"**, not Scrobblie.
      Consistent with ShazamKit's `SHManagedSession`, which records for the app and requires the app's mic permission (WWDC23 10051).
      LIKELY the indicator attributes that recording to the system recognition service; Apple does not document the attribution.
      Separate from Always-On, as the setting text says.
  - **Mechanism not published.**
    - LIKELY: Always-On = the process stays alive even while no music plays, so it can see playback start. That would explain the battery drain.
    - LIKELY: Off = alive only during playback (the Marvis pattern).
    - App Review accepted it; LIKELY the `audio` background mode is justified by the real background-listening (microphone) feature. UNVERIFIED.
- **Other clients:**
  - Eavescrob, QuietScrob and Finale: catch-up only (launch / Background App Refresh), with the known gaps.
  - The official Last.fm app: users open it periodically to scan.
  - Scrobbler for ListenBrainz: developer says system-wide scrobbling is blocked ([MetaBrainz](https://community.metabrainz.org/t/native-listenbrainz-app-for-ios-scrobbler-for-listenbrainz-2-0-is-out/814939)).
  - AirScrobble: ShazamKit via microphone.
- **Other iOS mechanisms, none of which give per-track events while suspended:**
  - silent push / CloudKit subscription (low priority, ~2–3/hour, dropped after force-quit: [Apple](https://developer.apple.com/documentation/usernotifications/pushing-background-updates-to-your-app));
  - `BGContinuedProcessingTask` (user-started, finite work);
  - widgets (whether an extension can read `systemMusicPlayer` is UNKNOWN);
  - AVAudioSession hints (only *that* something plays);
  - Shortcuts automation "Music is opened/closed" (VERIFIED trigger exists; fires on UI open/close only, could run a snapshot App Intent).
- **Recently played, per-surface gaps ([thread 845320](https://developer.apple.com/forums/thread/845320), checked).** Reports conflict by account:
  - one account: albums, singles, own and editorial playlists appear;
  - another (single TR-storefront account): plays started from Library / Favorite Songs / own playlists are missing, while Search and Stations appear;
  - re-authenticating fixed one account, not another.
- **Mac sees iPhone plays?**
  - Recently played is per account, so a Mac poll sees iPhone, HomePod and CarPlay plays too (exact IDs, no times, repeats collapsed, gaps above).
  - Latency from play to appearance is UNKNOWN (anecdotes: minutes to hours).
  - iCloud-synced library play counts reaching the Mac: reported sporadic or broken for years, undocumented (LIKELY unreliable; e.g. [MacRumors](https://forums.macrumors.com/threads/music-app-syncing-playcount-issues.2470106/)).
- **Custom metadata side channel: not viable.**
  - On iOS, `MPMediaItem` metadata (play count, rating, comments, grouping) is get-only ([docs](https://developer.apple.com/documentation/mediaplayer/mpmediaitem)).
  - Only playlists are writable (MusicKit `createPlaylist`/`add`/`edit`, own playlists only).
  - MusicKit library writes are unavailable on macOS ([thread 844902](https://developer.apple.com/forums/thread/844902)).
  - Playlist membership carries no times and syncs with unknown delay.
  - Use our own CloudKit private database instead (durable store; pushes are hints only).
- **Apple privacy export "Apple Music Play Activity.csv" (checked, Jan 2026 column list, [SamTheGeek](https://github.com/SamTheGeek/apple-music-history/blob/main/docs/play-activity-columns.md)).**
  - Has: per-play start/end timestamps, play duration, start/end position, end reason, repeat flag, device type, container.
  - Lacks: track ID, ISRC and catalog ID (Shelf Content Identifier ~0.5% filled).
  - Manual request, up to ~7 days lag, no API.
  - Only usable to re-time plays already identified exactly, never to identify them (hard rule 2).

## Reconciliation review of the iOS / cross-device documents (2026-10-07)
History was linear (my commit then the other agent's); the work to reconcile was in the content. Fixed: (1) the "API never decides whether a listen occurred" rule contradicted the catch-up plan, so it now states the planned, flagged exception (AGENTS.md, decision 1);
(2) the VERIFIED label had been applied to forum posts, a vendor FAQ and read-only source reading; the convention is now VERIFIED / CHECKED / REPORTED / LIKELY / UNKNOWN and the iOS text was relabelled; (3) ARCHITECTURE no longer says iOS is "near-real-time at best" and notes that
"no profile/entitlements" holds for MusicKit only (CloudKit would need a profile); (4) decision 24 now carries its cost. Open for the owner: the proposed smaller path and re-ordering in CROSS_DEVICE.md §6 (server-side dedup, a designated catch-up device, server-visible marking of estimates, CloudKit deferred until measured).


## Server-side collision metadata and the owner's endpoint (2026-10-07)
- **ListenBrainz API (CHECKED, official docs):** unknown `additional_info` keys are accepted and kept; no edit-listen endpoint; delete is scheduled, not immediate; `GET /1/user/<name>/listens` takes `max_ts` XOR `min_ts`; duplicate handling is not documented. So collision metadata works only if written when the listen is first submitted.
- **The owner's endpoint is Multi-Scrobbler, not ListenBrainz (VERIFIED by probing, 2026-10-07).** It implements `POST /1/submit-listens`, `POST /api/listenbrainz*`, `GET /1/user/:name/playing-now`, `GET /1/validate-token` (always "Token valid"). `GET /1/user/<name>/listens` returns 404 (probe `--probe-listenbrainz`, `Pipeline` `recentListens`). **A device cannot read back what has been submitted.**
- **What Multi-Scrobbler does with our keys (CHECKED, source `ListenbrainzApiClient.ts`, `lzUtils.ts`, `EndpointListenbrainzSource.ts`):**
  - On ingest the whole `additional_info` object is kept on the play (`meta.brainz.additionalInfo`). Custom keys such as `linkedgate_air_*` survive inside Multi-Scrobbler.
  - On outgoing scrobbles to other clients, `playToListenPayload` builds `additional_info` from a fixed set (`media_player`, `origin_url`, `isrc`, `tracknumber`, `artist_mbids`, `duration`, `submission_client`...). Custom keys are NOT forwarded.
  - Multi-Scrobbler reads `isrc`, `duration`/`duration_ms`, `duration_played`, `music_service(_name)`, `submission_client` on ingest.
  - Its own duplicate/matching rules were not read. UNKNOWN.
- **Consequence:** server-side marking is feasible only as a hint stored in Multi-Scrobbler; the "dedup against the server" idea is impossible on this endpoint. *(Later overturned: a ListenBrainz account downstream of Multi-Scrobbler can be read; see "ListenBrainz read-back through Multi-Scrobbler".)*

## iOS device spike, first run (2026-10-07): VERIFIED on an iPhone 17 Pro Max, iOS 27.0
Throwaway logger `Tools/IOSPlaybackSpike` (`scripts/spike-ios.sh`, logs pulled to the git-ignored `logs/ios-spike/`). It records the system player
(`MPMusicPlayerController.systemMusicPlayer`) and MusicKit's `SystemMusicPlayer` to JSONL with a 1 s heartbeat. Signed development build (the iPhone was registered with the team for this).
The tester switched to the Music app to start playback, so most of the run had the spike **backgrounded**; one stretch (≈150 s) had it foregrounded while music played.

**Verified**
- **Suspended app observes nothing in real time.** Every background period shows a heartbeat gap (8 s to 191 s). On return, all missed notifications arrive in one burst stamped with the resume time. Items played while suspended have no usable times. Live capture on iOS needs the process alive; everything else is catch-up.
- **Foreground, repeat-one is visible by position wrap.** On a 51 s track: one `PlaybackStateDidChange` per loop (≈50.7 s apart), position 51 → 0.1, and **no** now-playing-item-change. Matches the tracker's wrap rule (PORTABILITY §7.7).
- **`repeatMode` is readable** (observed none → all → one → none; raw values 1, 3, 2, 1).
- **`playbackStoreID` is a real catalog ID, and the library items checked are no exception.** Seven IDs from the first run were looked up by exact ID (`MusicCatalogResourceRequest<Song>`, not text search); every one returned the same title, artist and duration the player reported (7 of 7). The second run's library read-back (`playCounts`, matching the song list by store ID) confirms which of these are library items: *On My Own* and *Bosozuku Gf* (both `isCloudItem == false`, protected assets, play counts 7 and 15) and the cloud items (*Bezos I/II*, *Boss Battle*, … with counts) are in the library. *Song M* and *Song D* are **not** in the library: for a streamed non-library play the player reports `isCloudItem == false`, so **`isCloudItem` does not tell you whether a song is in the library**. (An earlier version of this note called *Song M* a non-cloud library item; that was wrong.) So for library plays with a store ID the iPhone does not need `LibraryIndex` to find the catalog ID; it still needs the API for the ISRC.
- **Neither player source exposes an ISRC** (`isrc` was null in every snapshot, from `MPMediaItem` and from MusicKit's `Song`). The catalog lookup does: it returned ISRCs for all seven.
- **MusicKit's `SystemMusicPlayer` entry lags the `MPMusicPlayerController` item by a beat** right after a change; they agree afterwards. Use one source for the identity of a listen.

**Not proven / new risks**
- Every item had a non-zero store ID. A library song with **no** store ID (local file, never matched) was not in the sample, so the "refuse, do not guess" path on iOS is untested. The Mac's `LibraryIndex` stays as the fallback for that case.
- **MusicKit threw `DecodingError.dataCorrupted` on 3 of 10 typed catalog lookups** (*Bezos II*, *Bezos III*, *Boss Battle: Time Eater*) in the first run. **Not reproduced:** in the second run the typed request succeeded for all five IDs tried, including those three, and the raw `MusicDataRequest` path returned HTTP 200 with a full `attributes` object and the ISRC every time. Cause unknown (transient or batch-related); the evidence favours the raw-JSON path the Mac already uses, which never failed. Prefer it on iOS, and treat a decode error as retryable.
- Backgrounded repeat-one, "same song queued twice", and the silent keep-alive were not exercised. The play-count delta for a track looped while suspended was not captured (only the current item's count is logged).
- Single device, single OS version.

### Second spike run (2026-10-07): suspended repeat-one, play counts
- **Screen lock does not keep the app alive.** With the screen locked and music playing, the heartbeat stopped for 84 s and for 189 s; notifications arrived as a burst on unlock. Same as a plain background.
- **Loops played while suspended leave no usable trace in the app.** Repeat-one on *Song D* (65 s): about 1.3 loops in the first stretch and about 2.9 in the second. On return, the only evidence was a state change and a position that had wrapped (e.g. 65 → 38 → 0); the position at resume is not a loop count. Nothing recorded when the loops happened.
- **Play counts could not be tested with that track**, because it is not in the library (the song list has no item with its store ID), so there is no count to read. Library play counts did not change for any library item during the run, as expected (nothing library-resident was played). **Answered by the third run, below.**
- **Playing a non-library song** shows up with a valid store ID (`playbackStoreID` matched the catalog) but `isCloudItem == false` and no library entry, so catch-up from play counts can never recover repeats of non-library streams. Recently-played collapses repeats. Those repeats are lost if the app is suspended.
- "Same song queued twice" was not exercised.

### Third spike run (2026-10-07): library play counts DO recover suspended repeat-one loops
Repeat-one on *Song H* by Artist C (library song, 35.1 s, store ID `1625679281`), screen locked, app suspended (heartbeat gap 233 s):
- `playCount` was **4** at the last snapshot before suspension and **10** at the first snapshot after resume (+6).
- Playback ran about 243 s from the start of the track to resume: 6.9 loops, of which 6 completed. The count rose by the number of **completed** loops, immediately on resume (no sync delay observed).
- `lastPlayedDate` was ≈ 34 s before resume, i.e. at the end of the 6th loop (start + 6 × 35.13 s ≈ 33 s before resume), so it carries the time of the **last** counted play only. Earlier loops can be estimated as `lastPlayed − k × duration` **if** playback was uninterrupted, which is an estimate and must be flagged as one (`timing: estimated`).
- The app itself saw nothing in between: one `PlaybackStateDidChange` and a wrapped position on resume.
Consequences for catch-up (docs/CROSS_DEVICE.md §2):
- For **library songs**, a play-count delta recovers how many times a song was played while the app was suspended, including repeats that recently-played collapses. Snapshot counts for the items being played before suspension; diff on resume.
- It does **not** cover non-library streams (no library item, no count), and it cannot tell skipped-through plays from completed ones other than by the count rule itself (a partial play is not counted).
- One device, one song, one OS version, uninterrupted playback. Not tested: counts for plays on other devices, plays that were skipped part-way, or how Apple decides a play "counts" (assumed: played through, or past some threshold).
- "Same song queued twice" is still untested.

### Fourth and fifth spike runs (2026-10-25): catch-up dry run on the device
The spike linked the real `Pipeline` + `SystemPlayerSource` packages and ran the real catch-up against the iPhone's library with a stub resolver/submitter (nothing can send).
- **Cost:** reading the whole media library and saving the baseline took **370 ms**; a diff run 450 ms. The stored baseline is **≈0.96 MB** (the database file settled at ≈1.9 MB: SQLite reusing freed pages after `INSERT OR REPLACE`; not unbounded). No crash.
- **Positive path VERIFIED on the device (fifth run).** *Song H* by Artist C (35.1 s), repeat-one, phone locked ≈154 s: count 11 → 15, **4 candidates** flagged `reconstructed`/`estimated`, starts 35.0 / 36.0 / 35.0 s apart (whole-second rounding of 35.13 s), the last 35 s before its `lastPlayedDate` (5 s before the return). Matches 4 completed loops.
- **Count updates can lag, and I first misread that.** *Song N* by DJ Noriken (163.5 s, library) started paused at 49.8 s, so the first pass began ≈30% in and ran to the end. The library count read 1 at 22:08:09, 22:08:16 and 22:09:05 (after the pass ended at ≈22:08:03), and **2 by 22:10:50, with last-played 22:08:04**. So Apple **did** count a mid-track-start pass that reached the end, but the count was not visible for **at least 62 s and at most 166 s** after the play. (The first write-up of this run said the pass was not counted; that was wrong, it was the lag.) In the third run the count was visible immediately; what decides the delay is unknown.
- **That lag exposed a bug in the first catch-up planner:** the baseline (22:08:13) still had count 1, the next diff (22:13:34) saw count 2 with a last-played date *before* the baseline, and the "sync artifact" guard silently dropped it. Fixed: a play is accepted if it ended after the song's previously known last play and no earlier than `maxCountLag` (default 600 s) before the baseline; the live-play subtraction uses the same bound. Regression tests are built from these real numbers.
- **Still unknown:** Apple's exact rule for what counts as a play (the one observation is a pass from 30% in that reached the end and was counted), and what governs the update delay.

### Owner report (2026-10-26): a song added to the library mid-play was missed by catch-up
The owner played a few songs with the app closed; catch-up at the next launch (08:16) queued nothing. The device's `pipeline.sqlite` (copied off with `devicectl`): the only library song played since the previous baseline (just after 00:23) was *Song J* (255.3 s), count 1, last played 03:04:29. The owner had **added it to the library part-way through that play**, so it was absent from the baseline and the planner skipped it as "new to the library". Apple still counted the play that was underway when the song was added. Fixed: snapshots carry `MPMediaItem.dateAdded`; a song missing from the baseline but added after it (minus `maxCountLag`) is diffed from count 0. Regression test built from these numbers. The other songs that morning were presumably non-library streams, which have no count (unchanged limit, second spike run). **Fix not yet verified on the device.**

## ListenBrainz read-back through Multi-Scrobbler (2026-10-25, owner's account, VERIFIED by reading the public API)
Question: can catch-up check for plays another scrobbler already sent, given that Multi-Scrobbler itself cannot be read back (see "Server-side collision metadata")? The owner's other scrobbler is a custom wrapper around the Apple Music web app on Windows. It plays from the cloud library, so **its plays raise the shared library play counts** (owner), exactly the signal catch-up reads. HomePod and Apple TV plays raise them too and have no live capture at all.
- **Before:** the owner's ListenBrainz account had no Apple Music listens at all in its recent history (2026-09 to 2026-10), all from other sources. Multi-Scrobbler was not forwarding there.
- **After the owner added a ListenBrainz client to Multi-Scrobbler (config only, no code):** listens arrive within minutes and are readable from `GET https://api.listenbrainz.org/1/user/<name>/listens` with **no token** (listens are public).
- **Linked Gate AIR listens (3 of 3):** `isrc` intact; `origin_url` intact as `https://music.apple.com/song/<catalog ID>`, so the exact catalog ID survives; `apple_music_id` and every `linkedgate_air_*` key dropped (as predicted from Multi-Scrobbler's source); `submission_client: multi-scrobbler`, `music_service_name` set to our client name (apparently the Multi-Scrobbler source's name, not something Linked Gate AIR sends; not confirmed). Spotify IDs were **added** (`spotify_id`, album, artists) by the owner's transformer or Multi-Scrobbler's enrichment, alongside, not replacing, the Apple fields. ListenBrainz added a MusicBrainz recording ID for 2 of 3.
- **Wrapper listen (1 of 1):** `isrc` intact; **no Apple catalog ID anywhere**; `origin_url` is a **Spotify** URL. So the wrapper sends its catalog ID in a field Multi-Scrobbler does not forward, and `origin_url` was apparently filled by the Spotify enrichment when empty (Linked Gate AIR's Apple `origin_url` was kept, which fits; which component does it is not confirmed). It is labelled `media_player` / `music_service_name: "Apple Music Wrapper"`. No MusicBrainz mapping yet at +6 min.
- **The transformer may rewrite text** (that is its job; which titles it changed in these 4 listens was not checked) **but left `isrc`, `origin_url` and `listened_at` alone** in every case seen. Matching must therefore use IDs and time, never text.
- **Conclusion:** ISRC + a time window is an exact cross-client match key on this setup. The Apple catalog ID is a second key for Linked Gate AIR's own listens, and for the wrapper's if it sends `origin_url = https://music.apple.com/song/<id>` (a standard field, optional).
- **Not checked:** Multi-Scrobbler's forwarding delay under load or after an outage; whether Multi-Scrobbler or ListenBrainz drop duplicate `(track, listened_at)` submissions; a listen with no ISRC; ListenBrainz rate limits for this read pattern.
- Side note: the database in `~/Library/Application Support/Linked Gate AIR` ends on 2026-10-07; the build that produced these listens keeps its queue elsewhere (its own namespace, rule 3). Find the right one before comparing the server with a local queue.

## HIG review of the Mac and iPhone UI (2026-10-26)
Settings window, menu bar dropdown and the whole iPhone app, reviewed against the Apple HIG (the `hig-*` skills) and fixed (commits 638ddd7, 8c3f38f, d78f588).
- **The harness hid a sizing bug (VERIFIED on the real window).** `ui-preview` showed both Settings panes fine; the real Settings window was a fixed 450 pt: Accounts cut off its last row, General had ~200 pt of empty space. A grouped `Form` has no height of its own. After `.settingsPane()` the real window measured 312 pt (General) and 456 pt (Accounts), and it reopens on the last pane (checked by quitting and relaunching).
- **Footer shortcut hints were text only (code).** ⌘Y, ⌘, and ⌘Q were drawn but never registered; now `.keyboardShortcut`. NOT verified in the real dropdown: it can't be opened from a script (System Events `click` and `AXPress` on the status item open nothing), and test keystrokes went to Safari, the app in front.
- **Contrast (estimated from system colours over the popover background):** orange "queued" text on its own 14% tint ≈ 1.7:1 in light mode, red "failed" ≈ 2.5:1, tertiary timestamps ≈ 1.9:1; small text needs 4.5:1. Now a coloured dot with primary text, and secondary timestamps.
- **A wording override file silently won (VERIFIED).** A full copy of `Localizable.strings` in Application Support (from 2026-10-07) kept the old Settings labels on screen after the bundle changed. The owner didn't use it; removed (decision 34).
- **Simulator on macOS 27 / Xcode 27.1 (VERIFIED).** `xcodebuild -downloadPlatform iOS` installed iOS 27.1 (24A94425, 7.3 GB), whose only supported iPhone is "iPhone Duo" (`iPhone19,4`, resizable display), then went on to download iOS 27.0 (24A434, ~8 GB), which supports the standard iPhones (11–18 Pro Max). Standard iPhones need 27.0: `xcodebuild -downloadPlatform iOS -buildVersion 24A434`.
- **iPhone screens in the simulator.** A simulator has no Apple Music account and no playback, so the Debug build's `-previewScreens YES` shows `PreviewData`. Before/after captures (iPhone 17 Pro Max, iOS 27.0) showed: Mac wording on iOS ("Can't connect to Music.app"), small row buttons, a Server URL field that lost its label once filled, raw engine codes in History ("unmatched: notInLibrary"), and a desktop-style onboarding bar. All fixed behind `#if os(iOS)`. Not checked on the device with real data beyond installing and launching it.
- **Open:** the HIG says a menu bar extra should open a menu, not a popover; the dropdown stays a window for now (owner's call).
