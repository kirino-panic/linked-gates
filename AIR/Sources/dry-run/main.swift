// Replays a spike-logger JSONL through the tracker and prints the exact ListenBrainz JSON it would submit.
// Usage: dry-run [--events] [--isrc <catalogID>=<ISRC>]... <log.jsonl>...
import Foundation
import Tracker
import ISRCResolver

var showEvents = false
var resolve = false
var isrcs: [String: String] = [:]
var files: [String] = []
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    switch a {
    case "--events": showEvents = true
    case "--resolve": resolve = true
    case "--isrc":
        if let kv = args.popFirst(), let eq = kv.firstIndex(of: "=") {
            isrcs[String(kv[..<eq])] = String(kv[kv.index(after: eq)...])
        }
    default: files.append(a)
    }
}
guard !files.isEmpty else {
    FileHandle.standardError.write(Data("usage: dry-run [--events] [--resolve] [--isrc id=ISRC] <log.jsonl>...\n".utf8))
    exit(2)
}

let iso = ISO8601DateFormatter()
iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
let resolver: ISRCResolver? = resolve ? try ISRCResolver.fromEnvironment() : nil
func isrc(for t: TrackInfo) async -> String? {
    guard let c = t.catalogID else { return nil }
    if let m = isrcs[c] { return m }
    guard let resolver else { return nil }
    do { return try await resolver.resolveISRC(c) } catch { print("# ISRC lookup failed for \(c): \(error)"); return nil }
}

for f in files {
    let r = try LogReplay.run(url: URL(fileURLWithPath: f))
    print("### \(f)")
    if showEvents { for (at, e) in r.events { print("# \(iso.string(from: at)) event \(e)") } }
    for (at, o) in r.outputs {
        let t: TrackInfo, label: String
        switch o {
        case let .playingNow(x): t = x; label = "playing_now"
        case let .listen(x, _, played): t = x; label = "single played=\(String(format: "%.1f", played))s"
        }
        print("# \(iso.string(from: at)) \(label) [\(t.identity)]")
        print(ListenBrainzPayload.prettyJSON(ListenBrainzPayload.payload(for: o, isrc: await isrc(for: t))))
    }
}
