import SwiftUI
import MelodiniqStrings
import MelodiniqCore
import Pipeline

/// The status row. While a song is on screen (playing or paused) there is nothing to wait for, so the row stays out of the way: it shows
/// only for problems, for "waiting for activity" when nothing is on screen, and for the failed/queued badges.
struct SourceStatusHeader: View {
    let status: SourceStatus
    let counts: QueueCounts
    let showsTrack: Bool

    /// Healthy with a song on screen: no status to report. (Keying this on "playing" put "waiting for activity" above a paused song.)
    private var statusIsQuiet: Bool { if case .running = status { return showsTrack } else { return false } }

    static func isVisible(status: SourceStatus, counts: QueueCounts, showsTrack: Bool) -> Bool {
        SourceStatusHeader(status: status, counts: counts, showsTrack: showsTrack).showsAnything
    }

    private var showsAnything: Bool { !statusIsQuiet || counts.failed > 0 || counts.pending > 0 }

    private var dot: Color {
        switch status { case .running: .green; case .starting: .yellow; case .restarting: .orange; case .unavailable: .red }
    }
    private var text: String {
        switch status {
        case .running: Str.popoverStatusWaiting.text
        case .starting: Str.popoverStatusStarting.text
        case .restarting: Str.popoverStatusRestarting.text
        // The iPhone has no Music.app to connect to; its reason (player access) is in the detail line.
        #if os(iOS)
        case .unavailable: Str.phoneStatusUnavailable.text
        #else
        case .unavailable: Str.popoverStatusUnavailable.text
        #endif
        }
    }
    private var detail: String? {
        switch status { case let .unavailable(why): why; case let .restarting(why): why; default: nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ViewThatFits(in: .horizontal) {
                statusRow(horizontal: true)
                statusRow(horizontal: false)
            }
            if !statusIsQuiet, let detail { Text(detail).font(.caption).foregroundStyle(UIStyle.secondaryText).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
    private func statusRow(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        return layout {
            if !statusIsQuiet {
                HStack(spacing: 8) {
                    Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(text).font(.subheadline.weight(.semibold))
                }
            }
            // Badges alone start at the leading edge on iPhone; the Mac popover aligns them right.
            #if os(iOS)
            if horizontal && !statusIsQuiet { Spacer() }
            #else
            if horizontal { Spacer() }
            #endif
            if counts.failed > 0 { Badge(text: Str.popoverBadgeFailed.with(counts.failed), tint: .red) }
            if counts.pending > 0 { Badge(text: Str.popoverBadgeQueued.with(counts.pending), tint: .orange) }
        }
    }

}

/// A count with a coloured dot. The words stay in the primary label colour: orange or red text on a pale tint of itself was
/// about 1.7:1 and 2.5:1 in light mode, far under the 4.5:1 small text needs (HIG: accessibility, colour contrast).
struct Badge: View {
    let text: String, tint: Color
    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(tint).frame(width: 6, height: 6).accessibilityHidden(true)
            Text(text).font(.caption2.weight(.semibold)).foregroundStyle(.primary)
        }
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(.quaternary, in: Capsule())
    }
}

struct RecentRow: View {
    let record: ListenRecord
    var onRetry: (() -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var layout: AnyLayout {
        #if os(iOS)
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 10))
        #else
        AnyLayout(HStackLayout(spacing: 10))
        #endif
    }

    var body: some View {
        let status = ListenStatus(record)
        layout {
            HStack(alignment: .top, spacing: 10) {
                StatusIcon(status: status)
                VStack(alignment: .leading, spacing: 2) {
                    #if os(iOS)
                    Text(record.track.title).font(.body).trackLineLimit()
                    Text(record.track.artist ?? "").font(.subheadline).foregroundStyle(UIStyle.secondaryText).trackLineLimit()
                    #else
                    Text(record.track.title).font(.callout).lineLimit(1)
                    Text(record.track.artist ?? "").font(.caption).foregroundStyle(UIStyle.secondaryText).lineLimit(1)
                    #endif
                }
            }
            Spacer(minLength: 0)
            // Bordered, so the action doesn't read as one more timestamp; secondary text, as tertiary was under 2:1 in light mode.
            if status == .failed, let onRetry {
                Button(action: onRetry) { Text(Str.commonRetry.text).rowActionSize() }.buttonStyle(.bordered)
            } else if status == .held, let onRetry {
                Button(action: onRetry) { Text(Str.listenActionSendAnyway.text).rowActionSize() }.buttonStyle(.bordered)
            } else {
                Text(Format.when(record)).font(.caption).foregroundStyle(UIStyle.secondaryText)
            }
        }
        #if os(iOS)
        .padding(.horizontal, 16).padding(.vertical, 8)   // touch: rows and their buttons near the 44 pt target (HIG: layout, iOS)
        #else
        .padding(.horizontal, 14).padding(.vertical, 5)
        #endif
        .contentShape(Rectangle())
        #if os(macOS)
        .help(record.outcome ?? status.label)
        #endif
    }
}

extension View {
    /// Small next to a pointer, full size under a finger (the small one is well under the 44 pt touch target).
    func rowActionSize() -> some View {
        #if os(iOS)
        frame(minWidth: 44, minHeight: 44)
        #else
        font(.caption)
        #endif
    }
}

/// A menu-style row. The shortcut it shows is the one it registers: the hints used to be plain text, so ⌘Y did nothing.
struct FooterButton: View {
    let title: String
    let key: KeyEquivalent
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                Text("⌘" + String(key.character).uppercased()).foregroundStyle(hovering ? Color.white.opacity(0.8) : Color.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(hovering ? Color.accentColor.opacity(0.9) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(hovering ? Color.white : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(key, modifiers: .command)
        .onHover { hovering = $0 }
        .padding(.horizontal, 4)
    }
}

public struct MenuBarContent: View {
    let model: EngineModel
    let setupMessage: String?
    let onOpenHistory: () -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    public init(model: EngineModel, setupMessage: String? = nil, onOpenHistory: @escaping () -> Void = {},
                onOpenSettings: @escaping () -> Void = {}, onQuit: @escaping () -> Void = {}) {
        self.model = model; self.setupMessage = setupMessage
        self.onOpenHistory = onOpenHistory; self.onOpenSettings = onOpenSettings; self.onQuit = onQuit
    }

    public var body: some View {
        VStack(spacing: 0) {
            if SourceStatusHeader.isVisible(status: model.sourceStatus, counts: model.counts, showsTrack: model.nowPlaying != nil) {
                SourceStatusHeader(status: model.sourceStatus, counts: model.counts, showsTrack: model.nowPlaying != nil)
                Divider()
            }
            if let now = model.nowPlaying {
                NowPlayingCard(now: now)
            } else {
                EmptyNowPlaying(message: setupMessage ?? Str.nowplayingEmptyMessage.text)
            }
            Divider()
            if model.recent.isEmpty {
                Text(Str.popoverRecentEmpty.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            } else {
                VStack(spacing: 0) {
                    Text(Str.popoverRecentHeader.text).font(.caption.weight(.semibold)).foregroundStyle(UIStyle.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
                    ForEach(model.recent.prefix(5)) { r in
                        RecentRow(record: r, onRetry: { Task { await model.retry(r.id) } })
                    }
                }
                .padding(.bottom, 6)
            }
            Divider()
            VStack(spacing: 0) {
                FooterButton(title: Str.popoverFooterHistory.text, key: "y", action: onOpenHistory)
                FooterButton(title: Str.popoverFooterSettings.text, key: ",", action: onOpenSettings)
                FooterButton(title: Str.popoverFooterQuit.text, key: "q", action: onQuit)
            }
            .padding(.vertical, 6)
        }
        .frame(width: 340)
    }
}
