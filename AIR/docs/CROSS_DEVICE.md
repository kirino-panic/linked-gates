# Cross-device scrobbling: listen identity, catch-up and iCloud sync

**Status:** plan (2026-10-07), nothing below is built yet. Evidence for every platform claim is in [FINDINGS.md](../FINDINGS.md) ("iOS scrobbling").
Labels as in [PORTABILITY.md](PORTABILITY.md): **VERIFIED**, **LIKELY**, **UNKNOWN**.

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
- Pushes are hints only (low priority, throttled, dropped after force-quit: VERIFIED). Each device also fetches when it runs.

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
0. **In parallel, early: iOS device spike.** A throwaway logger on the owner's iPhone: is `playbackStoreID` the exact catalog ID for library-view plays; can repeat-one be seen; notification behaviour on backgrounding. The answers shape §1's fields, so get them before the schema is final.
1. **Listen identity** (§1) in `Pipeline`: fields, migration of the existing queue, tests. History UI shows provenance and origin.
2. **Catch-up on the Mac** (§2): reconstructed candidates from recently played + library play counts, coverage windows from the adapter session, review policy, tests from recorded probes.
   First measure recently-played latency and depth (`melodiniq-probe --watch`).
3. **CloudKit on the Mac** (§4):
   - **First verify CloudKit works for a Developer ID–signed app** (UNVERIFIED). This adds an iCloud capability to the App ID (rule 9: disclose).
   - Then merge/claim logic behind a protocol, tested with a fake store; real round trip on one device, including restore after a fresh install.
4. **iOS app**: `SystemPlayerSource`, event recorder and replay fixtures, iOS catch-up, the factored controller, adapted screens (PORTABILITY §5–§6, §8).
5. **Two-device verification:** races, watermarks, Mac asleep for days, iPhone offline, force-quit.
6. **Keep-alive decision** (PORTABILITY §7.2) with measured battery cost.

## Open questions
- Recently-played depth and latency (catch-up frequency depends on them).
- CloudKit with Developer ID distribution.
- Does the owner's ListenBrainz-compatible server support deleting a listen (for "exact replaces estimate")?
- Maximum hold for reconstructed listens; default review policy for uncorroborated candidates.
