import Foundation

/// The recorder format for the iOS source: one JSON-encoded `PlayerSnapshot` per line. Sessions recorded on a device replay through
/// `SystemPlayerNormalizer` + `PlaybackTracker` on the Mac, exactly as the adapter logs do (docs/PORTABILITY.md §8).
public enum PlayerSnapshotLog {
    private static var encoder: JSONEncoder {
        let e = JSONEncoder(); e.dateEncodingStrategy = .secondsSince1970; e.outputFormatting = [.sortedKeys]; return e
    }
    private static var decoder: JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .secondsSince1970; return d }

    /// One line, newline included.
    public static func line(_ s: PlayerSnapshot) throws -> Data { try encoder.encode(s) + Data("\n".utf8) }

    /// Skips lines that are not snapshots rather than failing the whole session.
    public static func read(_ data: Data) -> [PlayerSnapshot] {
        data.split(separator: UInt8(ascii: "\n")).compactMap { try? decoder.decode(PlayerSnapshot.self, from: Data($0)) }
    }
}
