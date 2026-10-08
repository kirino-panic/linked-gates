// Melodiniq live driver: a thin command-line shell around MelodiniqEngine + AdapterSource.
//
// Usage: melodiniq-live [--live] [--submit-unmatched=yes|no] [--events] [--no-record]
//   --live                     submit to your ListenBrainz-compatible server (MELODINIQ_LB_URL; token from MELODINIQ_LB_TOKEN or
//                              `melodiniq-auth listenbrainz`; plain http only for hosts in MELODINIQ_LB_ALLOW_HTTP_HOST).
//                              Without it, payloads are only printed.
//   --submit-unmatched=yes|no  listens whose ISRC can definitively not be found: submit without it (default) or drop.
//                              Also MELODINIQ_SUBMIT_UNMATCHED. Transient failures always stay queued and retry.
//   --events                   also print a line whenever the now-playing track changes
//   --no-record                don't write logs/<time>-live.jsonl (a replayable copy of the adapter stream)
// Needs MELODINIQ_AM_KEY_PATH / _KEY_ID / _TEAM_ID. Run `melodiniq-auth` once so library-view plays can be matched.
// Env: ADAPTER_DIR (default ./vendor/mediaremote-adapter). State: ~/Library/Application Support/melodiniq/
import Foundation
import Darwin
import Tracker
import MelodiniqCore
import AdapterSource

setvbuf(stdout, nil, _IOLBF, 0)
func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }

let args = Set(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> String? { args.first { $0.hasPrefix(name + "=") }.map { String($0.dropFirst(name.count + 1)) } }
let env = ProcessInfo.processInfo.environment
let unmatchedText = flag("--submit-unmatched") ?? env["MELODINIQ_SUBMIT_UNMATCHED"] ?? "yes"
guard let submitUnmatched = ["yes": true, "true": true, "1": true, "no": false, "false": false, "0": false][unmatchedText.lowercased()] else {
    err("--submit-unmatched must be yes or no"); exit(2)
}

let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

do {
    let setup = try await EnvironmentConfiguration.make(live: args.contains("--live"), submitUnmatched: submitUnmatched)
    setup.notes.forEach { err("note: \($0)") }

    let adapterDir = URL(fileURLWithPath: env["ADAPTER_DIR"] ?? FileManager.default.currentDirectoryPath + "/vendor/mediaremote-adapter")
    var recordURL: URL?
    if !args.contains("--no-record") {
        recordURL = URL(fileURLWithPath: "logs/\(iso.string(from: Date()).replacingOccurrences(of: ":", with: "-"))-live.jsonl")
        err("recording adapter stream to \(recordURL!.path)")
    }
    let engine = MelodiniqEngine(configuration: setup.configuration, source: AdapterSource(adapterDirectory: adapterDir, recordTo: recordURL))

    signal(SIGINT, SIG_IGN)
    let sigint = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
    sigint.setEventHandler { err("stopped"); exit(0) }
    sigint.resume()

    try await engine.start()
    let counts = await engine.counts()
    if counts.pending > 0 { err("\(counts.pending) listen(s) still queued from a previous run") }
    err("watching Music.app (Ctrl-C to stop). \(setup.isLive ? "LIVE" : "Dry run: nothing is submitted"). Unmatched listens: \(submitUnmatched ? "submitted without ISRC" : "dropped").")

    var lastTrack: String?
    for await e in engine.events {
        let now = iso.string(from: Date())
        switch e {
        case let .sourceStatus(s): err("source: \(s)")
        case let .playingNowSent(t): print("# \(now) playing_now: \(t.artist ?? "?") – \(t.title)")
        case let .listenQueued(t, _, played): print("# \(now) listen reached threshold (\(String(format: "%.1f", played))s): \(t.artist ?? "?") – \(t.title)  → queued")
        case let .listenReport(r): print("# \(now) listen #\(r.id) \"\(r.title)\": \(r.outcome)")
        case let .warning(w): err("warning: \(w)")
        case let .nowPlaying(n):
            if args.contains("--events"), n.track.title != lastTrack {
                lastTrack = n.track.title
                print("# \(now) now playing: \(n.track.artist ?? "?") – \(n.track.title) [\(n.track.identity)]")
            }
        case .queueCounts: break
        }
    }
} catch {
    err("error: \(error)"); exit(1)
}
