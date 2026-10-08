import XCTest
@testable import MusicUser

final class LibraryIndexTests: XCTestCase {
    private func song(_ id: String, _ cat: String?, _ name: String, _ artist: String, _ album: String, _ ms: Int?, isrc: String? = nil) -> LibrarySong {
        LibrarySong(libraryID: id, catalogID: cat, isrc: isrc, name: name, artist: artist, album: album, durationMs: ms)
    }

    func testParsesRealResponseShape() {
        // Shape taken from an actual /v1/me/library/songs?include=catalog entry.
        let json = """
        {"data":[{"id":"i.V7BKmVehZVWbz0z","type":"library-songs",
          "attributes":{"name":"a.i.ngel (Become God)","artistName":"Virtual Self","albumName":"Virtual Self - EP","durationInMillis":300851,
                        "playParams":{"catalogId":"1701891630","id":"i.V7BKmVehZVWbz0z","isLibrary":true,"kind":"song"}},
          "relationships":{"catalog":{"data":[{"id":"1701891630","type":"songs","attributes":{"isrc":"QMUY41700233"}}]}}},
          {"id":"i.local","type":"library-songs","attributes":{"name":"Home Recording","artistName":"Me","albumName":"","durationInMillis":1000}}]}
        """
        let songs = LibraryIndex.parse(pages: [Data(json.utf8)])
        XCTAssertEqual(songs.count, 2)
        XCTAssertEqual(songs[0].catalogID, "1701891630"); XCTAssertEqual(songs[0].isrc, "QMUY41700233")
        XCTAssertNil(songs[1].catalogID)
        let idx = LibraryIndex(songs: songs)
        XCTAssertEqual(idx.match(title: "a.i.ngel (Become God)", artist: "Virtual Self", album: "Virtual Self - EP", durationSeconds: 300.851),
                       .match(catalogID: "1701891630", isrc: "QMUY41700233"))
        XCTAssertEqual(idx.match(title: "Home Recording", artist: "Me", album: nil, durationSeconds: 1), .notCatalogLinked)
    }

    func testNormalizationIgnoresCaseWhitespaceAndCurlyQuotes() {
        let idx = LibraryIndex(songs: [song("i.1", "10", "Don't Stop", "The  Band", "Album", 200_000)])
        XCTAssertEqual(idx.match(title: "don\u{2019}t  stop", artist: "THE BAND", album: "album", durationSeconds: 200), .match(catalogID: "10", isrc: nil))
    }

    func testAlbumAndDurationMustAgree() {
        let idx = LibraryIndex(songs: [song("i.1", "10", "T", "A", "Album", 200_000)])
        XCTAssertEqual(idx.match(title: "T", artist: "A", album: "Other", durationSeconds: 200), .notFound)
        XCTAssertEqual(idx.match(title: "T", artist: "A", album: "Album", durationSeconds: 203), .notFound)
        XCTAssertEqual(idx.match(title: "T", artist: "A", album: "Album", durationSeconds: 201.2), .match(catalogID: "10", isrc: nil))
        // album/duration unspecified ⇒ not constrained
        XCTAssertEqual(idx.match(title: "T", artist: "A", album: nil, durationSeconds: nil), .match(catalogID: "10", isrc: nil))
    }

    func testDuplicatesWithSameCatalogIDAreUnambiguous() {
        let idx = LibraryIndex(songs: [song("i.1", "10", "T", "A", "Al", 200_000, isrc: "X1"), song("i.2", "10", "T", "A", "Al", 200_000)])
        XCTAssertEqual(idx.match(title: "T", artist: "A", album: "Al", durationSeconds: 200), .match(catalogID: "10", isrc: "X1"))
    }

    func testDisagreeingEntriesRefuse() {
        let two = LibraryIndex(songs: [song("i.1", "10", "T", "A", "Al", 200_000), song("i.2", "11", "T", "A", "Al", 200_500)])
        XCTAssertEqual(two.match(title: "T", artist: "A", album: "Al", durationSeconds: 200.2), .ambiguous(catalogIDs: ["10", "11"]))
        let mixed = LibraryIndex(songs: [song("i.1", "10", "T", "A", "Al", 200_000), song("i.2", nil, "T", "A", "Al", 200_000)])
        XCTAssertEqual(mixed.match(title: "T", artist: "A", album: "Al", durationSeconds: 200), .ambiguous(catalogIDs: ["10"]))
    }
}
