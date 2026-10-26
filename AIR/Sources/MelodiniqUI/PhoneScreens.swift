#if os(iOS)
import SwiftUI
import MelodiniqStrings
import MelodiniqCore
import Pipeline

// The iPhone's screens (docs/PORTABILITY.md §6): a tab bar with Now Playing, History and Settings, built from the same blocks as the Mac
// popover, history window and settings (NowPlayingCard, RecentRow, the account sections) but laid out for a narrow, touch screen.
// Verify these in the simulator or on a device, never from the macOS `ui-preview` harness.

public struct PhoneRootView: View {
    let model: EngineModel
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    let setupMessage: String?
    @State private var tab: Tab = .nowPlaying

    enum Tab: Hashable { case nowPlaying, history, settings }

    public init(model: EngineModel, settings: AppSettings, accounts: any AccountsActions, setupMessage: String?, initialTab: Int = 0) {
        self.model = model; self.settings = settings; self.accounts = accounts; self.setupMessage = setupMessage
        _tab = State(initialValue: [Tab.nowPlaying, .history, .settings][min(max(initialTab, 0), 2)])
    }

    public var body: some View {
        TabView(selection: $tab) {
            PhoneNowPlayingView(model: model, setupMessage: setupMessage, onSeeAll: { tab = .history })
                .tabItem { Label(Str.phoneTabNowPlaying.text, systemImage: "music.note") }.tag(Tab.nowPlaying)
            PhoneHistoryView(model: model)
                .tabItem { Label(Str.phoneTabHistory.text, systemImage: "clock.arrow.circlepath") }.tag(Tab.history)
                .badge(model.counts.failed)   // HIG: a tab badge for critical information (0 shows none)
            PhoneSettingsView(settings: settings, accounts: accounts)
                .tabItem { Label(Str.phoneTabSettings.text, systemImage: "gearshape") }.tag(Tab.settings)
        }
    }
}

struct PhoneNowPlayingView: View {
    let model: EngineModel
    let setupMessage: String?
    let onSeeAll: () -> Void

    // An inset-grouped list with a large title, like the other tabs and the system apps; it was the Mac popover's blocks with
    // hand-drawn dividers in a scroll view.
    var body: some View {
        NavigationStack {
            List {
                let showsTrack = model.nowPlaying != nil
                if SourceStatusHeader.isVisible(status: model.sourceStatus, counts: model.counts, showsTrack: showsTrack) {
                    Section { SourceStatusHeader(status: model.sourceStatus, counts: model.counts, showsTrack: showsTrack).listRowInsets(EdgeInsets()) }
                }
                Section {
                    Group {
                        if let now = model.nowPlaying { NowPlayingCard(now: now) } else { EmptyNowPlaying(message: setupMessage ?? Str.nowplayingEmptyMessage.text) }
                    }
                    .listRowInsets(EdgeInsets())
                }
                Section {
                    if model.recent.isEmpty {
                        Text(Str.popoverRecentEmpty.text).foregroundStyle(.secondary)
                    } else {
                        ForEach(model.recent.prefix(8)) { r in
                            RecentRow(record: r, onRetry: { Task { await model.retry(r.id) } }).listRowInsets(EdgeInsets())
                        }
                        Button(Str.popoverFooterHistory.text, action: onSeeAll)
                    }
                } header: {
                    Text(Str.popoverRecentHeader.text)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(Str.phoneTabNowPlaying.text)
        }
    }
}

struct PhoneHistoryView: View {
    let model: EngineModel
    @State private var filter: HistoryView.Filter = .all
    @State private var search = ""

    private var rows: [ListenRecord] {
        model.recent.filter { r in
            let status = ListenStatus(r)
            switch filter {
            case .all: break
            case .attention: if ![.failed, .notSubmitted, .held].contains(status) { return false }
            case .queued: if ![.waiting, .retrying].contains(status) { return false }
            }
            guard !search.isEmpty else { return true }
            return [r.track.title, r.track.artist ?? "", r.track.album ?? ""].contains { $0.localizedCaseInsensitiveContains(search) }
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker(Str.historyFilterLabel.text, selection: $filter) {
                        ForEach(HistoryView.Filter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().listRowInsets(EdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14))
                }
                Section {
                    ForEach(rows) { r in
                        VStack(alignment: .leading, spacing: 2) {
                            RecentRow(record: r, onRetry: { Task { await model.retry(r.id) } })
                            // Only a failure's reason (the server's own message) is worth showing. The others are engine codes
                            // ("unmatched: notInLibrary") that the status icon already says in words; the Mac keeps them in a tooltip.
                            if let outcome = r.outcome, ListenStatus(r) == .failed {
                                Text(outcome).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 16).padding(.bottom, 8)
                            }
                        }
                        .listRowInsets(EdgeInsets())
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(text: $search, prompt: Str.historySearchPrompt.text)
            .overlay {
                if rows.isEmpty {
                    ContentUnavailableView(model.recent.isEmpty ? Str.historyEmptyNoneTitle.text : Str.historyEmptyFilteredTitle.text, systemImage: "music.note.list",
                                           description: Text(model.recent.isEmpty ? Str.historyEmptyNoneMessage.text : Str.historyEmptyFilteredMessage.text))
                }
            }
            .navigationTitle(Str.phoneTabHistory.text)
        }
    }
}

struct PhoneSettingsView: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions

    var body: some View {
        NavigationStack {
            Form {
                ScrobblingSection(settings: settings, showsCatchUp: true, accounts: accounts)
                AppleMusicSection(accounts: accounts)
                ServerSection(settings: settings, accounts: accounts)
            }
            .navigationTitle(Str.phoneTabSettings.text)
        }
    }
}
#endif
