import XCTest
@testable import MelodiniqStrings

/// The shipped text for a key. Tests compare against this, never against literal wording, so refining the strings file never breaks them.
private func shipped(_ s: Str) -> String { Strings.builtIn(s.rawValue)! }

final class StringsFileTests: XCTestCase {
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
