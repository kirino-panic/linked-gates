# Brief: Apple Music → ListenBrainz scrobbler for macOS (exploration spike)

## What we're building

A macOS background scrobbler for Music.app that submits listens to a ListenBrainz-compatible server. It has three hard requirements:

1. **Exact ISRCs** for every Apple Music catalog track, taken from the catalog ID Music.app exposes. No fuzzy search for catalog tracks.
2. **Real-time listening tracking.** Only time actually played counts toward a listen. Pauses, seeks and gaps don't count.
3. **Correct repeat handling.** Repeat-one loops and replays each count as separate listens, each with its own start timestamp.

The downstream server converts ISRCs to Spotify metadata, so the ISRC is the most important field in every submission.

**This task is exploration, not the finished app.** Answer the open questions below with real evidence from this Mac. Then build the smallest working pieces that prove the approach.

## Current understanding (verify, don't trust)

### Catalog ID
Music.app posts the distributed notification `com.apple.Music.playerInfo` on playback changes. For Apple Music catalog tracks, its userInfo has previously included a `Store URL` key shaped like:

```
itmss://itunes.com/album?p=<albumId>&i=<songId>
```

The `i=` value is the Apple Music catalog song ID. Observing this notification needs no Automation permission.

Known caveats:
- The notification's `PersistentID` is unreliable for catalog tracks; it is sometimes missing entirely.
- Catalog tracks' database IDs change between reads.
- **Use the `i=` catalog ID as track identity.**

### ISRC lookup
`GET https://api.music.apple.com/v1/catalog/us/songs/{id}` returns `attributes.isrc`. This needs a developer token: a JWT signed with a MusicKit `.p8` key from a paid Apple Developer account. The `catalog ID → ISRC` mapping is stable, so cache it permanently.

### Position, seeks and repeats
MediaRemote.framework is blocked for third-party apps since macOS 15.4. The working route is [ungive/mediaremote-adapter](https://github.com/ungive/mediaremote-adapter), or its Swift package fork [ejbills/mediaremote-adapter](https://github.com/ejbills/mediaremote-adapter). It runs the Apple-signed `/usr/bin/perl` to load a helper framework, then streams JSON.

- Useful keys: `elapsedTime`, `timestamp`, `playbackRate`, `duration`, `repeatMode`, `playing`, `title`, `artist`, `album`.
- It does **not** expose a store ID or ISRC, so it is for position only, not identity.
- Its `test` command reports whether the adapter still works. If it fails, fall back to AppleScript polling of `player position`.

### ListenBrainz rules
- Send `playing_now` on track start, with no `listened_at`.
- Send `single` once played time reaches `min(duration / 2, 240s)`.
- `listened_at` is the playback **start** time.
- Put these in `additional_info`:
  - `isrc`
  - `duration_ms`
  - `music_service: "music.apple.com"`
  - `origin_url` (the music.apple.com song URL)
  - `submission_client`, `submission_client_version`
  - `apple_music_id`, a custom field (ListenBrainz keeps unknown fields)
- Docs: https://listenbrainz.readthedocs.io/en/latest/users/json.html

### Prior art
- [hakula139/listenbrainz-scrobbler](https://github.com/hakula139/listenbrainz-scrobbler) is a Python scrobbler that polls AppleScript.
  - Worth reading for its threshold and repeat logic and its tests.
  - It sends no ISRC or catalog ID.
  - It admits it can't distinguish a natural repeat from a seek back to the start.
- No existing scrobbler found extracts the catalog ID. Don't fork one.

## Phase 1: Evidence spike (do this first)

Build a throwaway Swift CLI, `spike-logger`. It writes timestamped JSONL to `./logs/` from two sources side by side:

1. Every `com.apple.Music.playerInfo` notification, with the full userInfo dumped raw.
2. The mediaremote-adapter `stream` output, run with `--no-artwork`.

Then **ask me to play each scenario below, one at a time**. I'm the one at the Mac with Music open. Log each run with a scenario label:

| # | Scenario | What we need to learn |
|---|----------|----------------------|
| 1 | Song in my library (added from Apple Music) | Is `Store URL` present? Which keys? |
| 2 | Streamed song **not** in my library | **Critical:** is `Store URL` / `i=` present? |
| 3 | Local file, or an upload that isn't matched | What identity is available at all? |
| 4 | Apple Music radio station or live radio | What comes through; should it be skipped? |
| 5 | Repeat-one: let a song loop twice | Does playerInfo re-fire on each loop? What does the adapter show at the loop point? |
| 6 | Manual seek to near the end, then drag back to 0:00 | Can this be told apart from scenario 5? |
| 7 | Pause for 30s, then resume | Event shape and timestamp behaviour |
| 8 | Skip after 10s | Clean track-change events |
| 9 | Same song queued twice back-to-back (no repeat mode) | How does it differ from repeat-one? |

**Deliverable:** `FINDINGS.md` answering each "what we need to learn" cell with quoted log excerpts. Flag anything that contradicts the "current understanding" section above.

**Stop after Phase 1 and report back** if scenario 2 does not produce a catalog ID. If that happens, the ISRC strategy needs rethinking before building anything else.

## Phase 2: ISRC resolver

Only do this if Phase 1 confirms the catalog ID.

- A small Swift module: `resolveISRC(catalogID) async throws -> ISRC?`
- Uses the Apple Music API with a developer token.
- The token is generated from a `.p8` key whose path and key/team IDs come from env or config. **Never commit the key or token; add them to .gitignore.**
- Cache results in SQLite (`catalog_id → isrc, fetched_at`).
- Test it against catalog IDs captured in the Phase 1 logs.

## Phase 3: Playback tracker state machine

A pure, unit-testable state machine. It takes normalized events (`trackChanged`, `position`, `rateChanged`, `seek`) and emits `playingNow(track)` and `listen(track, startedAt, playedSeconds)`.

Rules:
- Only observed play time at rate > 0 accumulates.
- Gaps over 10s between observations don't count.
- Starting mid-track credits only what was observed.
- **Repeat:** same catalog ID, position goes from the last ~5s of the track to the first ~3s, and no seek was observed → new listen with a new `listened_at`.
- A seek back to the start is not a repeat. It counts as a restart only if you decide it should, and that decision should be documented in `FINDINGS.md`.
- Tests should replay the real JSONL logs from Phase 1 as fixtures. Add synthetic cases too.

## Out of scope for now

- Menu-bar UI, installers, LaunchAgent packaging
- Submitting to a live server (a dry-run printer that shows the exact JSON payload is enough)
- Fuzzy ISRC fallback for local files. Just record that they have no catalog ID.

## Constraints

- Swift, macOS 15+ (whatever this Mac runs; check with `sw_vers`).
- Keep secrets in env or config outside the repo.
- Prefer small, inspectable pieces over a framework.
- When unsure about Music.app behaviour, add a logging scenario and ask me to run it. Don't guess.
