import XCTest
@testable import MelodiniqStrings

/// The shipped text for a key. Tests compare against this, never against literal wording, so refining the strings file never breaks them.
private func shipped(_ s: Str) -> String { Strings.builtIn(s.rawValue)! }

final class StringsFileTests: XCTestCase {
    override func setUp() { Strings.setOverrideURL(nil) }
    override func tearDown() { Strings.setOverrideURL(nil) }

    func testEveryKeyInTheFileHasACaseAndViceVersa() {
        let file = Strings.builtInKeys
        let cases = Set(Str.allCases.map(\.rawValue))
        XCTAssertEqual(file.subtracting(cases), [], "keys in Localizable.strings with no `Str` case (add the case, or delete the line)")
        XCTAssertEqual(cases.subtracting(file), [], "`Str` cases missing from Localizable.strings (the screen would show the raw key)")
        XCTAssertGreaterThan(file.count, 100)
    }

    func testNoTextIsEmptyAndNoneEqualsItsKey() {
        for s in Str.allCases {
            let t = Strings.builtIn(s.rawValue) ?? ""
            XCTAssertFalse(t.trimmingCharacters(in: .whitespaces).isEmpty, "\(s.rawValue) is empty")
            XCTAssertNotEqual(t, s.rawValue)
        }
    }

    func testEveryTemplateFormatsSafely() {
        for s in Str.allCases {
            let t = Strings.builtIn(s.rawValue)!
            let ph = Strings.placeholders(in: t)
            // positional placeholders only (so editors can reorder them), each position used once
            XCTAssertEqual(Set(ph.map { $0.split(separator: ":")[0] }).count, ph.count, "\(s.rawValue): repeated placeholder position")
            XCTAssertFalse(t.contains("%@") || t.contains("%d"), "\(s.rawValue): use %1$@ / %1$d")
            let args: [CVarArg] = ph.map { (p: String) -> CVarArg in p.hasSuffix(":@") ? ("x" as NSString) : (7 as Int) }
            let out = String(format: t, locale: nil, arguments: args)
            XCTAssertFalse(out.contains("%1$"), "\(s.rawValue): placeholder left unfilled")
        }
    }

    func testPlaceholderParsing() {
        XCTAssertEqual(Strings.placeholders(in: "Scrobbles at %1$@"), ["1:@"])
        XCTAssertEqual(Strings.placeholders(in: "%2$@ then %1$d"), ["1:d", "2:@"])
        XCTAssertEqual(Strings.placeholders(in: "100%% done"), [])
        XCTAssertEqual(Strings.placeholders(in: "plain"), [])
        XCTAssertEqual(Strings.placeholders(in: "%@ and %d"), ["1:@", "2:d"])
        XCTAssertEqual(Strings.placeholders(in: "%1$ld items"), ["1:d"])
    }

    func testFormattingFillsPlaceholders() {
        XCTAssertEqual(Str.nowplayingScrobblesAt.with("1:52"), String(format: shipped(.nowplayingScrobblesAt), "1:52"))
        XCTAssertTrue(Str.nowplayingScrobblesAt.with("1:52").contains("1:52"))
        XCTAssertTrue(Str.popoverBadgeFailed.with(3).contains("3"))
        XCTAssertEqual(Str.popoverStatusRestarting.text, shipped(.popoverStatusRestarting))
    }

    func testNonASCIITextSurvivesTheFile() {
        // The file is UTF-8 and uses typographic punctuation; none of it may come back mangled.
        let all = Str.allCases.map(shipped).joined()
        XCTAssertTrue(all.contains("’") || all.contains("…"), "expected typographic characters in the shipped text")
        XCTAssertFalse(all.contains("\u{FFFD}"), "replacement character: the file was decoded with the wrong encoding")
    }
}

final class StringsOverrideTests: XCTestCase {
    private var file: URL!

    override func setUp() {
        file = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("strings-\(UUID().uuidString).strings")
        Strings.setOverrideURL(file)
    }
    override func tearDown() { try? FileManager.default.removeItem(at: file); Strings.setOverrideURL(nil) }

    private func write(_ text: String) { try! text.write(to: file, atomically: true, encoding: .utf8); Strings.reloadOverrides() }

    func testOverrideReplacesOnlyTheNamedKeys() {
        write(#"""
        /* my wording */
        "popover.status.waiting" = "Listening along";
        "common.retry" = "Try again";
        """#)
        XCTAssertEqual(Str.popoverStatusWaiting.text, "Listening along")
        XCTAssertEqual(Str.commonRetry.text, "Try again")
        XCTAssertEqual(Str.commonSave.text, shipped(.commonSave))   // untouched
        XCTAssertTrue(Strings.overrideProblems.isEmpty)
    }

    func testOverrideMayReorderPlaceholdersAndUseQuotesAndNewlines() {
        write(#""accounts.server.http.title" = "Trust \"%1$@\"\nover plain http";"#)
        XCTAssertEqual(Str.accountsServerHttpTitle.with("100.1.2.3"), "Trust \"100.1.2.3\"\nover plain http")
        write(#""nowplaying.scrobblesAt" = "at %1$@ it counts";"#)
        XCTAssertEqual(Str.nowplayingScrobblesAt.with("0:30"), "at 0:30 it counts")
    }

    func testEditedPlaceholdersAreRejectedBecauseTheyCouldCrash() {
        write(#"""
        "nowplaying.scrobblesAt" = "Scrobbles soon";
        "popover.badge.failed" = "%1$d failed, %2$d more";
        "popover.badge.queued" = "%1$@ queued";
        """#)
        XCTAssertEqual(Str.nowplayingScrobblesAt.with("1:00"), String(format: shipped(.nowplayingScrobblesAt), "1:00"))   // placeholder removed → built-in
        XCTAssertEqual(Str.popoverBadgeFailed.with(2), String(format: shipped(.popoverBadgeFailed), 2))   // extra placeholder → built-in
        XCTAssertEqual(Str.popoverBadgeQueued.with(4), String(format: shipped(.popoverBadgeQueued), 4))   // wrong type → built-in
        XCTAssertEqual(Strings.overrideProblems.count, 3)
    }

    func testUnknownKeysAreReportedAndIgnored() {
        write(#""popover.status.waitting" = "typo";"#)
        XCTAssertEqual(Strings.overrideProblems.count, 1)
        XCTAssertTrue(Strings.overrideProblems[0].contains("popover.status.waitting"))
        XCTAssertEqual(Str.popoverStatusWaiting.text, shipped(.popoverStatusWaiting))
    }

    func testBrokenFileFallsBackToBuiltInText() {
        write(#""popover.status.waiting" = "missing semicolon""#)
        XCTAssertEqual(Str.popoverStatusWaiting.text, shipped(.popoverStatusWaiting))
        XCTAssertEqual(Strings.overrideProblems.count, 1)
    }

    func testEditsAreSeenWithoutRestartAndRemovingTheFileRestoresDefaults() {
        write(#""common.save" = "Keep";"#)
        XCTAssertEqual(Str.commonSave.text, "Keep")
        write(#""common.save" = "Store";"#)
        XCTAssertEqual(Str.commonSave.text, "Store")
        try? FileManager.default.removeItem(at: file); Strings.reloadOverrides()
        XCTAssertEqual(Str.commonSave.text, shipped(.commonSave))
        XCTAssertTrue(Strings.overrideProblems.isEmpty)
    }
}
