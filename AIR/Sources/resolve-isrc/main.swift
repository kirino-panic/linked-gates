// Look up ISRCs for Apple Music catalog IDs. Needs MELODINIQ_AM_KEY_PATH / _KEY_ID / _TEAM_ID (or APPLE_MUSIC_*) in the environment.
// Usage: resolve-isrc <catalogID>... | --from-log <log.jsonl>...
import Foundation
import ISRCResolver
import Tracker

var ids: [String] = []
var args = CommandLine.arguments.dropFirst()
while let a = args.popFirst() {
    if a == "--from-log", let f = args.popFirst() {
        let r = try LogReplay.run(url: URL(fileURLWithPath: f))
        for t in r.playingNows { if let c = t.catalogID, !ids.contains(c) { ids.append(c) } }
    } else { ids.append(a) }
}
guard !ids.isEmpty else {
    FileHandle.standardError.write(Data("usage: resolve-isrc <catalogID>... | --from-log <log.jsonl>...\n".utf8))
    exit(2)
}
do {
    let resolver = try ISRCResolver.fromEnvironment()
    for id in ids {
        do { print("\(id)\t\(try await resolver.resolveISRC(id) ?? "(none)")") }
        catch { print("\(id)\tERROR \(error)") }
    }
} catch {
    FileHandle.standardError.write(Data("setup error: \(error)\n".utf8)); exit(1)
}
