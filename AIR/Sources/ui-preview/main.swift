// Renders the SwiftUI screens, with sample data, to PNGs (light and dark) so the design can be reviewed without launching the app.
// Usage: ui-preview [output-directory] [--strings <override.strings>]   (default ./ui-snapshots)
// --strings renders with a hand-edited override file, to see wording changes without building the app.
import AppKit
import SwiftUI
import MelodiniqUI
import MelodiniqCore
import MelodiniqStrings

var positional: [String] = []
var stringsFile: String?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let a = arguments.next() { if a == "--strings" { stringsFile = arguments.next() } else { positional.append(a) } }
Strings.setOverrideURL(stringsFile.map { URL(fileURLWithPath: $0) })   // nil: snapshots show the shipped text, not whatever is in Application Support
let outDir = URL(fileURLWithPath: positional.first ?? "ui-snapshots")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
let app = NSApplication.shared
app.setActivationPolicy(.accessory)

/// Borderless windows normally can't become key, and macOS keeps windows on-screen. We want an active (accent-coloured) window that nobody sees.
final class OffscreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

@MainActor func snapshot<V: View>(_ name: String, size: CGSize? = nil, backdrop: Bool = true, _ content: V) {
    for dark in [false, true] {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let root = AnyView(content.background(backdrop ? Color(nsColor: .windowBackgroundColor) : .clear))
        let host = NSHostingView(rootView: root)
        host.appearance = appearance
        let fit = host.fittingSize
        let frame = NSRect(origin: .zero, size: size ?? fit)
        let window = OffscreenWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = appearance
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless()
        window.makeKey()
        host.frame = frame
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        defer { window.orderOut(nil) }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
        host.cacheDisplay(in: host.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            let file = outDir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
            try? png.write(to: file)
            print("wrote \(file.path) (\(Int(frame.width))x\(Int(frame.height)) pt)")
        }
    }
}

/// A real titled window (so the SwiftUI toolbar exists), captured from its frame view.
@MainActor func snapshotWindow<V: View>(_ name: String, size: CGSize, _ content: V) {
    for dark in [false, true] {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let controller = NSHostingController(rootView: content)
        let window = OffscreenWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
        window.title = "Melodiniq History"
        window.titleVisibility = .hidden        // the app uses .windowToolbarStyle(.unified(showsTitle: false))
        window.appearance = appearance
        window.setContentSize(size)
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.orderFrontRegardless(); window.makeKey()
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
        guard let frame = window.contentView?.superview else { continue }
        frame.layoutSubtreeIfNeeded()
        guard let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { continue }
        frame.cacheDisplay(in: frame.bounds, to: rep)
        if let png = rep.representation(using: .png, properties: [:]) {
            let file = outDir.appendingPathComponent("\(name)-\(dark ? "dark" : "light").png")
            try? png.write(to: file); print("wrote \(file.path) (\(Int(frame.bounds.width))x\(Int(frame.bounds.height)) pt)")
        }
        window.orderOut(nil)
    }
}

/// A synthetic square "album cover" as PNG bytes.
@MainActor func sampleCover(_ a: NSColor, _ b: NSColor) -> Data {
    let size = NSSize(width: 600, height: 600)
    let image = NSImage(size: size, flipped: false) { rect in
        NSGradient(starting: a, ending: b)?.draw(in: rect, angle: 315)
        NSColor.white.withAlphaComponent(0.85).setFill()
        NSBezierPath(ovalIn: NSRect(x: 150, y: 150, width: 300, height: 300)).fill()
        a.setFill(); NSBezierPath(ovalIn: NSRect(x: 260, y: 260, width: 80, height: 80)).fill()
        return true
    }
    let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
    return rep.representation(using: .png, properties: [:])!
}

@MainActor func run() {
    let defaults = UserDefaults(suiteName: "melodiniq.preview")!
    defaults.removePersistentDomain(forName: "melodiniq.preview")
    let settings = AppSettings(defaults: defaults)
    settings.listenBrainzURL = "http://100.64.0.10:8000"; settings.allowPlainHTTP = true
    let ready = MockAccounts()

    let cover = sampleCover(.systemPink, .systemIndigo)
    snapshot("popover-playing", MenuBarContent(model: PreviewData.model(nowPlaying: PreviewData.playing(artwork: cover))))
    let clean = PreviewData.records().filter { $0.state == "done" }
    snapshot("popover-playing-clean", MenuBarContent(model: PreviewData.model(nowPlaying: PreviewData.playing(artwork: cover), records: clean)))
    snapshot("popover-idle", MenuBarContent(model: PreviewData.model(nowPlaying: nil, records: clean)))
    snapshot("popover-no-artwork", MenuBarContent(model: PreviewData.model()))
    snapshot("popover-scrobbled", MenuBarContent(model: PreviewData.model(nowPlaying: PreviewData.playing(played: 118, artwork: cover))))
    snapshot("popover-library-paused", MenuBarContent(model: PreviewData.model(nowPlaying: PreviewData.playing(played: 12, catalog: nil, isPlaying: false))))
    snapshot("popover-unavailable", MenuBarContent(model: PreviewData.model(status: .unavailable("The adapter self-test failed (exit 1); macOS may have blocked it."), nowPlaying: nil, records: [])))
    snapshot("popover-needs-setup", MenuBarContent(model: PreviewData.model(status: .running, nowPlaying: nil, records: []), setupMessage: "Add your Apple Music key in Settings to start."))
    snapshot("history", size: CGSize(width: 780, height: 380), HistoryView(model: PreviewData.model()))
    snapshotWindow("history-window", size: CGSize(width: 780, height: 420), HistoryView(model: PreviewData.model()))
    snapshot("settings-general", SettingsView(settings: settings, accounts: ready))
    snapshot("settings-accounts", SettingsView(settings: settings, accounts: ready, initialTab: .accounts))
    let lanDefaults = UserDefaults(suiteName: "melodiniq.preview4")!
    lanDefaults.removePersistentDomain(forName: "melodiniq.preview4")
    let lanSettings = AppSettings(defaults: lanDefaults)
    lanSettings.listenBrainzURL = "http://192.0.2.10:9078"; lanSettings.allowPlainHTTP = true
    let blocked = ServerCheck("Couldn’t reach the server: The Internet connection appears to be offline. [NSURLErrorDomain -1009]\n\nmacOS may be blocking Melodiniq from your local network. Allow it in System Settings → Privacy & Security → Local Network, then test again.", ok: false)
    snapshot("settings-server-error", SettingsView(settings: lanSettings, accounts: ready, initialTab: .accounts, previewServerResult: blocked))
    snapshot("settings-accounts-empty", SettingsView(settings: AppSettings(defaults: UserDefaults(suiteName: "melodiniq.preview2")!), accounts: MockAccounts(setup: SetupStatus()), initialTab: .accounts))
    for step in 0..<4 { snapshot("onboarding-\(step)", OnboardingView(settings: settings, accounts: ready, initialStep: step, onFinish: {})) }
}
MainActor.assumeIsolated { run() }
