// Read-only probe of the signed-in user's Apple Music data, to find out what exact joins exist between
// what Music.app reports and catalog IDs. Raw responses are saved under logs/probe/<time>/ (local only; gitignored).
// Usage: melodiniq-probe [--max-pages N] | --watch | --index | --match-log <log.jsonl>...   (--watch: poll recently-played every 5s and timestamp each new entry)
import Foundation
import ISRCResolver
import MusicUser
import Tracker

func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
var maxPages = 20
var watch = false
var buildIndex = false
var matchLogs: [String] = []
var a = CommandLine.arguments.dropFirst()
while let x = a.popFirst() { if x == "--max-pages", let n = a.popFirst().flatMap(Int.init) { maxPages = n } else if x == "--watch" { watch = true } else if x == "--index" { buildIndex = true } else if x == "--match-log", let f = a.popFirst() { matchLogs.append(f) } }

func json(_ d: Data) -> [String: Any] { (try? JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:] }
func tally(_ keys: [String]) -> String {
    Dictionary(keys.map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.value > $1.value }.map { "\($0.key)×\($0.value)" }.joined(separator: ", ")
}

struct Entry: Equatable { var type: String; var id: String; var line: String }
func entries(_ d: Data) -> [Entry] {
    ((json(d)["data"] as? [[String: Any]]) ?? []).map { t in
        let attrs = t["attributes"] as? [String: Any] ?? [:]
        let pp = attrs["playParams"] as? [String: Any] ?? [:]
        let type = t["type"] as? String ?? "?", id = t["id"] as? String ?? "?"
        return Entry(type: type, id: id, line: "\(type)\tid=\(id)\tcatalogId=\(pp["catalogId"] as? String ?? "-")\tisrc=\(attrs["isrc"] as? String ?? "-")\t\(attrs["artistName"] as? String ?? "?") – \(attrs["name"] as? String ?? "?")")
    }
}

do {
    let gen = try DeveloperTokenGenerator.fromEnvironment()
    let api = AppleMusicUserAPI(developerTokens: gen, userToken: try UserToken.resolve())
    if buildIndex || !matchLogs.isEmpty {
        // Full library (no 2000 cap), saved raw for offline analysis.
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let dir = "logs/probe/\(stamp)-index"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let pages = try await api.getPages("/v1/me/library/songs",
                                           query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "include", value: "catalog")],
                                           maxPages: 1000,
                                           progress: { page, offset in err("fetching library page \(page) (offset \(offset ?? "0"))") })
        for (i, p) in pages.enumerated() { try p.write(to: URL(fileURLWithPath: "\(dir)/library-songs-\(i).json")) }
        let songs = LibraryIndex.parse(pages: pages)
        let index = LibraryIndex(songs: songs)
        // Self-consistency: if each library song were played (as Music.app would report it), would the join be unambiguous?
        var matched = 0, ambiguous = 0, unlinked = 0, other = 0, correct = 0
        for s in songs {
            switch index.match(title: s.name, artist: s.artist, album: s.album, durationSeconds: s.durationMs.map { Double($0) / 1000 }) {
            case .match(let id, _): matched += 1; if id == s.catalogID { correct += 1 }
            case .ambiguous: ambiguous += 1
            case .notCatalogLinked: unlinked += 1
            case .notFound: other += 1
            }
        }
        print("LIBRARY INDEX: \(songs.count) songs in \(pages.count) pages; \(songs.filter { $0.catalogID != nil }.count) catalog-linked, \(songs.filter { $0.isrc != nil }.count) with ISRC inline")
        print("  self-join (each song matched on title+artist+album+duration): unambiguous=\(matched) (correct=\(correct)), ambiguous=\(ambiguous), not catalog-linked=\(unlinked), other=\(other)")
        print("  raw pages saved in \(dir)/")
        for f in matchLogs {
            let r = try LogReplay.run(url: URL(fileURLWithPath: f))
            var seen = Set<String>()
            print("\nMATCH \(f)")
            for t in r.playingNows where seen.insert(t.identity).inserted {
                let how = t.catalogID != nil ? "catalog ID already known (\(t.catalogID!))" : "\(index.match(title: t.title, artist: t.artist ?? "", album: t.album, durationSeconds: t.durationSeconds))"
                print("  \(t.artist ?? "?") – \(t.title): \(how)")
            }
        }
        exit(0)
    }
    if watch {
        let q = [URLQueryItem(name: "limit", value: "10"), URLQueryItem(name: "types", value: "songs,library-songs")]
        let clock = ISO8601DateFormatter(); clock.formatOptions = [.withTime, .withColonSeparatorInTime, .withTimeZone]
        var known = entries(try await api.get("/v1/me/recent/played/tracks", query: q))
        print("watching recently-played every 5s (\(known.count) existing entries ignored). Ctrl-C to stop.")
        setvbuf(stdout, nil, _IOLBF, 0)
        while true {
            try await Task.sleep(nanoseconds: 5_000_000_000)
            let now = entries(try await api.get("/v1/me/recent/played/tracks", query: q))
            // New entries are the head of the list up to where the old list reappears (handles repeats of the same song).
            let k = (0...now.count).first { k in Array(now.dropFirst(k)) == Array(known.prefix(now.count - k)) } ?? now.count
            for e in now.prefix(k).reversed() { print("\(clock.string(from: Date()))  NEW  \(e.line)") }
            known = now
        }
    }
    let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
    let dir = "logs/probe/\(stamp)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)

    // 1. Library songs, with the catalog relationship included (one request chain gives catalogId + ISRC).
    let pages = try await api.getPages("/v1/me/library/songs",
                                       query: [URLQueryItem(name: "limit", value: "100"), URLQueryItem(name: "include", value: "catalog")],
                                       maxPages: maxPages)
    for (i, p) in pages.enumerated() { try p.write(to: URL(fileURLWithPath: "\(dir)/library-songs-\(i).json")) }
    let songs = pages.flatMap { (json($0)["data"] as? [[String: Any]]) ?? [] }
    var attrKeys: [String] = [], ppKeys: [String] = [], relKeys: [String] = []
    var withCatalogId = 0, withIncludedISRC = 0
    for s in songs {
        let attrs = s["attributes"] as? [String: Any] ?? [:]
        attrKeys += attrs.keys
        let pp = attrs["playParams"] as? [String: Any] ?? [:]
        ppKeys += pp.keys
        if pp["catalogId"] != nil { withCatalogId += 1 }
        let rels = s["relationships"] as? [String: Any] ?? [:]
        relKeys += rels.keys
        let cat = ((rels["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        if (cat?["attributes"] as? [String: Any])?["isrc"] != nil { withIncludedISRC += 1 }
    }
    print("LIBRARY SONGS: \(songs.count) (\(pages.count) pages\(pages.count == maxPages ? ", capped by --max-pages" : ""))")
    print("  attribute keys: \(tally(attrKeys))")
    print("  playParams keys: \(tally(ppKeys))")
    print("  relationship keys: \(tally(relKeys))")
    print("  with playParams.catalogId: \(withCatalogId)   with included catalog ISRC: \(withIncludedISRC)")
    if let first = songs.first {
        let d = try JSONSerialization.data(withJSONObject: first, options: [.prettyPrinted, .sortedKeys])
        print("  first entry:\n" + String(decoding: d, as: UTF8.self).split(separator: "\n").map { "    " + $0 }.joined(separator: "\n"))
    }

    // 2. Recently played (what Apple itself says you played; what multi-scrobbler's PR 725 uses).
    let recent = try await api.get("/v1/me/recent/played/tracks", query: [URLQueryItem(name: "limit", value: "10"),
                                                                           URLQueryItem(name: "types", value: "songs,library-songs")])
    try recent.write(to: URL(fileURLWithPath: "\(dir)/recent-played.json"))
    print("\nRECENTLY PLAYED:")
    for t in (json(recent)["data"] as? [[String: Any]]) ?? [] {
        let attrs = t["attributes"] as? [String: Any] ?? [:]
        let pp = attrs["playParams"] as? [String: Any] ?? [:]
        print("  \(t["type"] as? String ?? "?")\tid=\(t["id"] as? String ?? "?")\tcatalogId=\(pp["catalogId"] as? String ?? "-")\tisrc=\(attrs["isrc"] as? String ?? "-")\t\(attrs["artistName"] as? String ?? "?") – \(attrs["name"] as? String ?? "?")")
    }
    print("\nraw responses saved in \(dir)/")
} catch MusicUserError.noUserToken {
    err("not signed in: run `swift run melodiniq-auth` first"); exit(1)
} catch {
    err("probe failed: \(error)"); exit(1)
}
