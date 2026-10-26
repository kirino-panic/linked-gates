import SwiftUI
#if canImport(AppKit)
import AppKit
typealias PlatformImage = NSImage
#else
import UIKit
typealias PlatformImage = UIImage
#endif
import MelodiniqStrings
import MelodiniqCore
import Tracker

/// The album art Music reports for the current song, or a neutral placeholder when there is none (yet, or for tracks without artwork).
struct ArtworkView: View {
    let data: Data?
    var size: CGFloat = 56

    /// Decoding a JPEG on every redraw (the card updates once a second) would be wasteful.
    private static let cache: NSCache<NSNumber, PlatformImage> = { let c = NSCache<NSNumber, PlatformImage>(); c.countLimit = 6; return c }()

    private static func image(for data: Data?) -> PlatformImage? {
        guard let data, !data.isEmpty else { return nil }
        let key = NSNumber(value: data.hashValue ^ data.count)
        if let hit = cache.object(forKey: key) { return hit }
        guard let img = PlatformImage(data: data) else { return nil }
        cache.setObject(img, forKey: key)
        return img
    }

    var body: some View {
        if let image = Self.image(for: data) {
            let shape = RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            #if canImport(AppKit)
            Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                .frame(width: size, height: size).clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)).accessibilityHidden(true)
            #else
            Image(uiImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                .frame(width: size, height: size).clipShape(shape)
                .overlay(shape.strokeBorder(Color.primary.opacity(0.1), lineWidth: 0.5)).accessibilityHidden(true)
            #endif
        } else {
            ArtworkPlaceholder(size: size)
        }
    }
}

struct ArtworkPlaceholder: View {
    var size: CGFloat = 56
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.18, style: .continuous)
            .fill(LinearGradient(colors: [Color.accentColor.opacity(0.35), Color.accentColor.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay(Image(systemName: "music.note").font(.system(size: size * 0.4, weight: .medium)).foregroundStyle(Color.accentColor))
            .accessibilityHidden(true)
    }
}

/// A slim capsule progress bar. Drawn by hand so its colours are exact in every context (AppKit's ProgressView drops its tint when inactive).
struct ScrobbleProgressBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let fraction: Double
    let reached: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule().fill(reached ? Color.green : Color.accentColor)
                    .frame(width: max(fraction > 0 ? 6 : 0, geo.size.width * fraction))
            }
        }
        .frame(height: 6)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.3), value: fraction)
        .accessibilityElement()
        .accessibilityLabel(Str.nowplayingA11yProgress.text)
        .accessibilityValue(reached ? Str.nowplayingScrobbled.text : Str.nowplayingA11yPercent.with(Int(fraction * 100)))
    }
}

struct NowPlayingCard: View {
    let now: NowPlaying
    @Environment(\.dynamicTypeSize) private var typeSize

    private var layout: AnyLayout {
        #if os(iOS)
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12)) : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        #else
        AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        #endif
    }

    private var reached: Bool { now.thresholdSeconds.map { now.playedSeconds >= $0 } ?? false }
    private var fraction: Double {
        guard let t = now.thresholdSeconds, t > 0 else { return 0 }
        return min(1, now.playedSeconds / t)
    }
    private var subtitle: String { [now.track.artist, now.track.album].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ") }

    var body: some View {
        layout {
            ArtworkView(data: now.track.artworkData)
                .opacity(now.isPlaying ? 1 : 0.55)
            VStack(alignment: .leading, spacing: 5) {
                Text(now.track.title).font(.headline).trackLineLimit()
                Text(subtitle).font(.subheadline).foregroundStyle(UIStyle.secondaryText).trackLineLimit()

                ScrobbleProgressBar(fraction: fraction, reached: reached)
                    .padding(.top, 4)
                ViewThatFits(in: .horizontal) {
                    progressSummary(horizontal: true)
                    progressSummary(horizontal: false)
                }
                .font(.caption).foregroundStyle(UIStyle.secondaryText)

                if !now.isPlaying {
                    Label(Str.nowplayingPaused.text, systemImage: "pause.fill").font(.caption).foregroundStyle(UIStyle.secondaryText)
                        .padding(.top, 1)
                }
            }
        }
        #if os(iOS)
        .padding(16)
        #else
        .padding(14)
        #endif
        .accessibilityElement(children: .combine)
    }

    private func progressSummary(horizontal: Bool) -> some View {
        let layout = horizontal ? AnyLayout(HStackLayout()) : AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
        return layout {
            Text(Format.clock(now.playedSeconds)).monospacedDigit()
            if horizontal { Spacer() }
            if reached {
                Label { Text(Str.nowplayingScrobbled.text) } icon: {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                }
            } else if let t = now.thresholdSeconds {
                Text(Str.nowplayingScrobblesAt.with(Format.clock(t)))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// Phone titles can wrap; the menu-bar popover stays compact.
    func trackLineLimit() -> some View {
        #if os(iOS)
        lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        #else
        lineLimit(1)
        #endif
    }
}

struct EmptyNowPlaying: View {
    var message: String
    var body: some View {
        HStack(spacing: 12) {
            ArtworkPlaceholder().opacity(0.4)
            VStack(alignment: .leading, spacing: 3) {
                Text(Str.nowplayingEmptyTitle.text).font(.headline)
                Text(message).font(.subheadline).foregroundStyle(UIStyle.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        #if os(iOS)
        .padding(16)
        #else
        .padding(14)
        #endif
    }
}
