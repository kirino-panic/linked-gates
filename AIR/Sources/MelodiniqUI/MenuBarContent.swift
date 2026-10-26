import SwiftUI
import MelodiniqStrings
import MelodiniqCore
import Pipeline

/// The status row. While music is playing there is nothing to wait for, so the row stays out of the way: it shows only for problems,
/// for "waiting for activity" when nothing is playing, and for the failed/queued badges.
struct SourceStatusHeader: View {
    let status: SourceStatus
    let counts: QueueCounts
    let isPlaying: Bool

    /// Healthy and busy playing: no status to report.
    private var statusIsQuiet: Bool { if case .running = status { return isPlaying } else { return false } }

    static func isVisible(status: SourceStatus, counts: QueueCounts, isPlaying: Bool) -> Bool {
        SourceStatusHeader(status: status, counts: counts, isPlaying: isPlaying).showsAnything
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
        case .unavailable: Str.popoverStatusUnavailable.text
        }
    }
    private var detail: String? {
        switch status { case let .unavailable(why): why; case let .restarting(why): why; default: nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                if !statusIsQuiet {
                    Circle().fill(dot).frame(width: 8, height: 8).accessibilityHidden(true)
                    Text(text).font(.subheadline.weight(.semibold))
                }
                Spacer()
                if counts.failed > 0 { Badge(text: Str.popoverBadgeFailed.with(counts.failed), tint: .red) }
                if counts.pending > 0 { Badge(text: Str.popoverBadgeQueued.with(counts.pending), tint: .orange) }
            }
            if !statusIsQuiet, let detail { Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

struct Badge: View {
    let text: String, tint: Color
    var body: some View {
        Text(text).font(.caption2.weight(.semibold)).foregroundStyle(tint)
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(tint.opacity(0.14), in: Capsule())
    }
}

struct RecentRow: View {
    let record: ListenRecord
    var onRetry: (() -> Void)?

    var body: some View {
        let status = ListenStatus(record)
        HStack(spacing: 10) {
            StatusIcon(status: status)
            VStack(alignment: .leading, spacing: 1) {
                Text(record.track.title).font(.callout).lineLimit(1)
                Text(record.track.artist ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if status == .failed, let onRetry {
                Button(Str.commonRetry.text, action: onRetry).buttonStyle(.borderless).font(.caption)
            } else if status == .held, let onRetry {
                Button(Str.listenActionSendAnyway.text, action: onRetry).buttonStyle(.borderless).font(.caption)
            } else {
                Text(Format.when(record)).font(.caption).foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 5)
        .contentShape(Rectangle())
        #if os(macOS)
        .help(record.outcome ?? status.label)
        #endif
    }
}

struct FooterButton: View {
    let title: String, shortcut: String?
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title)
                Spacer()
                if let shortcut { Text(shortcut).foregroundStyle(.tertiary) }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(hovering ? Color.accentColor.opacity(0.9) : .clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .foregroundStyle(hovering ? Color.white : Color.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
            if SourceStatusHeader.isVisible(status: model.sourceStatus, counts: model.counts, isPlaying: model.nowPlaying?.isPlaying == true) {
                SourceStatusHeader(status: model.sourceStatus, counts: model.counts, isPlaying: model.nowPlaying?.isPlaying == true)
                Divider()
            }
            if let now = model.nowPlaying {
                NowPlayingCard(now: now)
            } else {
                EmptyNowPlaying(message: setupMessage ?? Str.nowplayingEmptyMessage.text)
            }
            Divider()
            if model.recent.isEmpty {
                Text(Str.popoverRecentEmpty.text).font(.caption).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
            } else {
                VStack(spacing: 0) {
                    Text(Str.popoverRecentHeader.text).font(.caption2.weight(.semibold)).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 2)
                    ForEach(model.recent.prefix(5)) { r in
                        RecentRow(record: r, onRetry: { Task { await model.retry(r.id) } })
                    }
                }
                .padding(.bottom, 6)
            }
            Divider()
            VStack(spacing: 0) {
                FooterButton(title: Str.popoverFooterHistory.text, shortcut: "⌘Y", action: onOpenHistory)
                FooterButton(title: Str.popoverFooterSettings.text, shortcut: "⌘,", action: onOpenSettings)
                FooterButton(title: Str.popoverFooterQuit.text, shortcut: "⌘Q", action: onQuit)
            }
            .padding(.vertical, 6)
        }
        .frame(width: 340)
    }
}
