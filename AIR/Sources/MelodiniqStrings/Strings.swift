import Foundation
import os

/// Looks up every user-facing string. Built-in text comes from `Resources/en.lproj/Localizable.strings`; an optional file in
/// Application Support overrides it key by key (see the comment at the top of the .strings file).
public enum Strings {
    /// `~/Library/Application Support/melodiniq/Localizable.strings`
    public static var defaultOverrideURL: URL {
        URL(fileURLWithPath: NSHomeDirectory() + "/Library/Application Support/melodiniq/Localizable.strings")
    }

    /// Problems found in the override file (unparseable file, rejected keys). Empty when everything applied.
    public static var overrideProblems: [String] { state.withLock { $0.refreshOverrideIfNeeded(); return $0.problems } }

    /// Point at another override file (tests), or `nil` to disable overrides entirely.
    public static func setOverrideURL(_ url: URL?) { state.withLock { $0.reset(overrideURL: url) } }

    /// Re-read the override file now (it is otherwise re-checked at most once a second).
    public static func reloadOverrides() { state.withLock { $0.lastCheck = .distantPast; $0.forceReload = true } }

    static func template(for key: String) -> String {
        state.withLock { $0.refreshOverrideIfNeeded(); return $0.override[key] ?? $0.defaults[key] ?? key }
    }

    /// The text as shipped, ignoring any override (used by the checks).
    static func builtIn(_ key: String) -> String? { state.withLock { $0.defaults[key] } }
    static var builtInKeys: Set<String> { state.withLock { Set($0.defaults.keys) } }

    static func format(_ key: String, _ args: [CVarArg]) -> String {
        String(format: template(for: key), locale: nil, arguments: args)
    }

    // MARK: placeholders

    /// The multiset of placeholders in a template, e.g. `["1:@", "2:d"]`. Used to refuse edits that would crash the formatter.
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

    // MARK: state

    private static let state = Locked(State())
    private static let log = Logger(subsystem: "app.melodiniq", category: "strings")

    private struct State {
        var defaults: [String: String] = State.loadBuiltIn()
        var override: [String: String] = [:]
        var problems: [String] = []
        var overrideURL: URL? = Strings.defaultOverrideURL
        var lastCheck = Date.distantPast
        var lastModified: Date?
        var forceReload = false

        static func loadBuiltIn() -> [String: String] {
            let bundle = Bundle.module
            let url = bundle.url(forResource: "Localizable", withExtension: "strings")
                ?? bundle.url(forResource: "Localizable", withExtension: "strings", subdirectory: nil, localization: "en")
            guard let url, let dict = NSDictionary(contentsOf: url) as? [String: String] else {
                Strings.log.error("built-in Localizable.strings could not be loaded")
                return [:]
            }
            return dict
        }

        mutating func reset(overrideURL: URL?) {
            self.overrideURL = overrideURL; override = [:]; problems = []; lastCheck = .distantPast; lastModified = nil; forceReload = true
        }

        /// Re-reads the override file when it changed (checked at most once a second).
        mutating func refreshOverrideIfNeeded() {
            let now = Date()
            guard now.timeIntervalSince(lastCheck) >= 1 else { return }
            lastCheck = now
            guard let url = overrideURL else { return }
            let modified = (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date
            guard forceReload || modified != lastModified else { return }
            forceReload = false
            lastModified = modified
            override = [:]; problems = []
            guard modified != nil else { return }           // file removed: back to built-in text
            guard let dict = NSDictionary(contentsOf: url) as? [String: String] else {
                problems = ["\(url.lastPathComponent) could not be parsed; using the built-in text."]
                Strings.log.error("override file could not be parsed")
                return
            }
            for (key, text) in dict {
                guard let builtIn = defaults[key] else { problems.append("“\(key)” is not a known string key; ignored."); continue }
                if Strings.placeholders(in: text) == Strings.placeholders(in: builtIn) { override[key] = text }
                else { problems.append("“\(key)” has different placeholders than the original (\(Strings.placeholders(in: builtIn).count) expected); ignored.") }
            }
            problems.forEach { Strings.log.error("\($0, privacy: .public)") }
        }
    }
}

/// A small lock-protected box (Foundation's OSAllocatedUnfairLock needs a newer deployment target than we want to assume).
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<R>(_ body: (inout Value) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&value) }
}

public extension Str {
    /// The text for strings without placeholders.
    var text: String { Strings.template(for: rawValue) }
    /// The text with its placeholders filled: `Str.popoverBadgeFailed.with(3)`.
    func with(_ args: CVarArg...) -> String { Strings.format(rawValue, args) }
}
