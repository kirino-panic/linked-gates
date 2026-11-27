import Foundation
import os

/// Looks up every user-facing string, from `Resources/en.lproj/Localizable.strings`.
/// (A per-key override file in Application Support existed until 2026-10-26; the owner didn't use it, so it was removed.)
public enum Strings {
    static func template(for key: String) -> String { builtInText[key] ?? key }

    /// The text as shipped (used by the checks).
    static func builtIn(_ key: String) -> String? { builtInText[key] }
    static var builtInKeys: Set<String> { Set(builtInText.keys) }

    static func format(_ key: String, _ args: [CVarArg]) -> String {
        String(format: template(for: key), locale: nil, arguments: args)
    }

    // MARK: placeholders

    /// The multiset of placeholders in a template, e.g. `["1:@", "2:d"]`. The checks use it to keep every template safe to format.
    static func placeholders(in template: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: #"%(?:(\d+)\$)?[hlqLzjt]*([@dDiuUxXoOfeEgGcCsSpaAF%])"#) else { return [] }
        var next = 1
        var out: [String] = []
        for m in re.matches(in: template, range: NSRange(template.startIndex..., in: template)) {
            let type = String(template[Range(m.range(at: 2), in: template)!])
            if type == "%" { continue }
            let pos = m.range(at: 1).location != NSNotFound ? Int(template[Range(m.range(at: 1), in: template)!])! : next
            if m.range(at: 1).location == NSNotFound { next += 1 }
            out.append("\(pos):\(type)")
        }
        return out.sorted()
    }

    // MARK: loading

    private static let log = Logger(subsystem: "linkedgates.air", category: "strings")

    private static let builtInText: [String: String] = {
        let bundle = Bundle.module
        let url = bundle.url(forResource: "Localizable", withExtension: "strings")
            ?? bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en")
        guard let url, let dict = NSDictionary(contentsOf: url) as? [String: String] else {
            log.error("built-in Localizable.strings could not be loaded")
            return [:]
        }
        return dict
    }()
}

public extension Str {
    /// The text for strings without placeholders.
    var text: String { Strings.template(for: rawValue) }
    /// The text with its placeholders filled: `Str.popoverBadgeFailed.with(3)`.
    func with(_ args: CVarArg...) -> String { Strings.format(rawValue, args) }
}
