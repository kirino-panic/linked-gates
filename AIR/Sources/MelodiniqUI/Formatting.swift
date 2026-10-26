import SwiftUI
import MelodiniqStrings
import MelodiniqCore
import Pipeline
import Tracker

/// An explicit semantic color avoids applying a second level of dimming inside Form footers.
/// Primary at 75% remains readable on both light and dark system surfaces.
enum UIStyle {
    static let secondaryText = Color.primary.opacity(0.75)
}


enum Format {
    static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// When a listen happened, for lists. An estimated time (a reconstructed listen) never reads as exact.
    static func when(_ r: ListenRecord, now: Date = Date()) -> String {
        let t = relative(r.listenedAt, now: now)
        return r.timing == .estimated ? Str.listenTimeEstimated.with(t) : t
    }

    static func whenAbsolute(_ r: ListenRecord) -> String {
        let t = r.listenedAt.formatted(date: .abbreviated, time: .shortened)
        return r.timing == .estimated ? Str.listenTimeEstimated.with(t) : t
    }

    static func relative(_ date: Date, now: Date = Date()) -> String {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: date, relativeTo: now)
    }
}

/// How a queue row is shown. The pipeline's states are an implementation detail; the UI speaks in these.
enum ListenStatus {
    case submitted, submittedWithoutISRC, waiting, retrying, failed, notSubmitted
    /// A caught-up play that couldn't be checked against other scrobblers: the user decides ("Send anyway").
    case held
    /// A caught-up play another scrobbler had already sent.
    case alreadyScrobbled

    init(_ r: ListenRecord) {
        switch r.state {
        case "done": self = (r.outcome ?? "").contains("unmatched") ? .submittedWithoutISRC : .submitted
        case "failed": self = .failed
        case "skipped": self = (r.outcome ?? "").hasPrefix("covered:") ? .alreadyScrobbled : .notSubmitted
        case "held": self = .held
        default: self = (r.outcome ?? "").hasPrefix("retry") ? .retrying : .waiting
        }
    }

    var symbol: String {
        switch self {
        case .submitted: "checkmark.circle.fill"
        case .submittedWithoutISRC: "checkmark.circle"
        case .waiting: "clock"
        case .retrying: "arrow.triangle.2.circlepath"
        case .failed: "exclamationmark.triangle.fill"
        case .notSubmitted: "minus.circle"
        case .held: "hand.raised"
        case .alreadyScrobbled: "checkmark.circle.badge.questionmark"
        }
    }

    var tint: Color {
        switch self {
        case .submitted: .green
        case .submittedWithoutISRC: .secondary
        case .waiting, .retrying, .held: .orange
        case .alreadyScrobbled: .secondary
        case .failed: .red
        case .notSubmitted: .secondary
        }
    }

    var label: String {
        switch self {
        case .submitted: Str.listenStatusSubmitted.text
        case .submittedWithoutISRC: Str.listenStatusSubmittedNoISRC.text
        case .waiting: Str.listenStatusWaiting.text
        case .retrying: Str.listenStatusRetrying.text
        case .failed: Str.listenStatusFailed.text
        case .notSubmitted: Str.listenStatusNotSubmitted.text
        case .held: Str.listenStatusHeld.text
        case .alreadyScrobbled: Str.listenStatusAlreadyScrobbled.text
        }
    }
}

struct StatusIcon: View {
    let status: ListenStatus
    @ScaledMetric(relativeTo: .body) private var iconWidth = 18.0

    var body: some View {
        Image(systemName: status.symbol)
            .foregroundStyle(status.tint)
            .imageScale(.medium)
            #if os(iOS)
            .frame(width: iconWidth)
            #else
            .frame(width: 18)
            #endif
            .accessibilityLabel(status.label)
            .help(status.label)
    }
}
