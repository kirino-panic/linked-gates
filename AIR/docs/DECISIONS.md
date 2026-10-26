# Decision log

> **"The brief"** in these records means the original task brief that started the project (an exploration spike with three hard requirements: exact ISRCs, real-time play-time tracking, correct repeat handling). It was removed from the tree; it is preserved in git history: `git show 76a0612:BRIEF.md`.

Short records of choices that shape the code, with the reason. Evidence for most of them is in [FINDINGS.md](../FINDINGS.md). Dates are when the decision was made.

| # | Decision | Why |
|---|---|---|
| 1 | The scrobbler is the source of truth for *what/when*; the API only enriches *what the track is* (2026-10-07) | The history endpoint has no timestamps and can't show repeats; the adapter has exact timing but no ISRC. Each fills the other's gap. Planned exception: flagged catch-up listens (decision 23) |
| 2 | Position and identity come from the mediaremote-adapter, not `com.apple.Music.playerInfo` | On macOS 27 `playerInfo` has no `Store URL`/ID and no position; the adapter exposes `uniqueIdentifier`, elapsed time and the loop counter |
| 3 | Repeat-one is detected by the `contentItemIdentifier` loop counter; the brief's position rule is only a fallback | Observed identically for library and streamed tracks; position math alone cannot separate a seek-to-0 from a loop |
| 4 | A seek (even to 0:00) never starts a new listen | Only real play time counts; one instance yields at most one listen |
| 5 | `playingNow` fires at first `rate > 0`; `listened_at` is back-computed from the position | `playing:true` can precede audio by ~10 s |
| 6 | Listens are queued with their real timestamp and submitted later | ListenBrainz accepts delayed submissions; outages and slow lookups must not lose or mis-time anything |
| 7 | Transient failures never count as "unmatched" | The submit-unmatched toggle must not push a listen out without its ISRC because Wi-Fi blipped |
| 8 | **No catalog text search fallback** | Owner distrusts fuzzy matches; exactness over coverage |
| 9 | Library-view plays resolve through `LibraryIndex` (exact fields within the user's library, refuse if ambiguous); history is only a tiebreaker | No API field links the local persistent ID to a library song; 98.7 % of a 4561-song library resolved unambiguously |
| 10 | Catalog IDs in `uniqueIdentifier` appear only for catalog-context plays | Verified by A/B of the same song from the Library view vs Home |
| 11 | End users never supply an Apple developer key; the app uses native MusicKit | A `.p8` can't ship in an app (extractable). The JWT path stays CLI-only |
| 12 | Developer ID direct distribution is the first shipping target | Verified end to end; the Mac App Store can't host the helper |
| 13 | The app has no dry-run mode and no developer-key UI (2026-10-07, owner) | Simplicity; with no server, listens simply wait |
| 14 | The app owns its Keychain items (bundle-ID namespace), never reads secret data to check presence, reads each once | 40 password prompts from sharing items with the differently-signed CLI and re-reading on every restart |
| 15 | One `processDue` pass at a time + atomic row claim | Reentrancy at each `await` produced duplicate scrobbles |
| 16 | All user-facing text in one editable `.strings` file with typed keys and a live override | The owner refines wording by hand; tests must not depend on wording |
| 17 | Plain-http servers need an explicit per-host allowance in the app (Tailscale/LAN) | The token is sent on every request; no auto-trust of `*.ts.net` or `100.64/10` |
| 18 | Window/toolbar visuals are verified on the real window | The harness cannot show the glass toolbar; one fix was wrong because of it |
| 19 | History filter uses the native segmented control with padded labels | A custom control nested inside the glass toolbar capsule looked wrong; the original problem was a forced fixed width |
| 20 | Tracker is pure; sources own the heartbeat | Deterministic replay of recorded sessions as tests |
| 21 | Cross-device features are built Mac-first, then the iOS port (2026-10-07, owner) | The shared work is platform-neutral and testable on an already-verified signed Mac build; catch-up helps Mac users on its own. An early iOS device spike runs in parallel so the listen schema isn't migrated twice. See [CROSS_DEVICE.md](CROSS_DEVICE.md) |
| 22 | No device depends on another being on; each captures, resolves and submits its own listens (2026-10-07, owner) | Macs sleep or are off while the iPhone plays. Sync removes duplicates and repeated work; it is never required for a listen to be sent |
| 23 | Listens carry a global UUID, origin device and provenance (`live` / `reconstructed`); reconstructed listens are marked as estimates and need a cross-device claim (planned) | Catch-up can't time plays; honesty over fabricated precision. Claims extend decision 15 across devices |
| 24 | iCloud (CloudKit private DB) syncs listens, coverage, and matching caches (ISRC, match cache, library index), never secrets (planned; **owner confirmed 2026-10-07**: wanted for cross-platform history, cross-device claims and shared caches) | Lets one device's resolution serve the other, keeps status consistent; tokens stay per device under rule 3 **Cost:** needs the iCloud capability and a provisioning profile (restricted entitlements), **verified under Developer ID 2026-10-07** (needs a registered device for archive and the production schema deployed; see CROSS_DEVICE §8) |
| 25 | The iPhone is the default catch-up device (2026-10-07, owner); the Mac keeps live capture and may catch up only when no iPhone is registered | The phone sees more of the listening; one reconstructor per account avoids double submissions |
| 26 | *(Partly superseded by 31: reading back is possible through a ListenBrainz account downstream of Multi-Scrobbler.)* Collision avoidance cannot rely on reading the server: the owner's endpoint (Multi-Scrobbler) has no read-listens API. Use deterministic estimated `listened_at` plus `melodiniq_*` keys written at submit time | Same unexplained play yields the same timestamp on any device; custom keys are kept inside Multi-Scrobbler but not forwarded (FINDINGS) |
| 27 | iOS repeats are held to the macOS standard: a repeat is only submitted as `live` when it was observed; unobserved repeats are `reconstructed` and flagged estimated, never silently counted live (2026-10-07, owner priority) | See PORTABILITY §7.7 |
| 28 | One App ID and one CloudKit container for the Mac and iPhone apps (2026-10-25, owner) | MusicKit and iCloud/CloudKit are already enabled on it; both apps share the container with no portal changes |
| 29 | *(Superseded by 30.)* CloudKit (step D) is **pinned**, not dropped; its sync model stays backend-neutral (2026-10-25, owner is also considering a Windows edition) | No CloudKit types in models; one small store protocol; deterministic UUIDs. The "PINNED" section it pointed to was never written; CROSS_DEVICE §9 replaces it |
| 30 | **No Windows edition. CloudKit (step D) is committed** (2026-10-25, owner) | The owner's Windows listening is covered by their own web-app wrapper, which scrobbles on its own. The store protocol stays (it is what makes merge logic testable with a fake store), but non-Apple access to CloudKit is no longer a goal. PORTABILITY §12 is kept as a record |
| 31 | **Other scrobblers on the same account are detected through an optional, read-only ListenBrainz check, not through CloudKit or signatures** (2026-10-25, owner) | CloudKit only sees Melodiniq devices. Any play another scrobbler sent reaches the user's ListenBrainz account; a reconstructed candidate with a server listen of the same ISRC (or catalog ID) in its time window is already covered. IDs survive Multi-Scrobbler and the owner's transformer, text does not (FINDINGS "ListenBrainz read-back"). Generic, so nothing is specific to the owner's setup; it fails closed (holds) when the check cannot run. See CROSS_DEVICE §9 |

