import SwiftUI
import MelodiniqStrings
import MelodiniqCore
import Pipeline

public struct HistoryView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all, attention, queued
        var id: String { rawValue }
        var title: String {
            switch self { case .all: Str.historyFilterAll.text; case .attention: Str.historyFilterAttention.text; case .queued: Str.historyFilterQueued.text }
        }
    }

    let model: EngineModel
    @State private var filter: Filter = .all
    @State private var search = ""
    @State private var selection: Set<ListenRecord.ID> = []

    public init(model: EngineModel) { self.model = model }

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

    private var retryable: [ListenRecord] { rows.filter { selection.contains($0.id) && ["failed", "skipped", "held"].contains($0.state) } }

    public var body: some View {
        table
            .searchable(text: $search, prompt: Str.historySearchPrompt.text)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    // The system's own segmented control: it gets the glass treatment and animations for free. No fixed width:
                    // forcing one is what crammed "Needs attention" before.
                    Picker(Str.historyFilterLabel.text, selection: $filter) {
                        // Segments are all as wide as the widest label, so pad every label a little: that is what gives the glass pill room.
                        ForEach(Filter.allCases) { Text("\u{2003}\($0.title)\u{2003}").accessibilityLabel($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().fixedSize()
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { for r in retryable { await model.retry(r.id) } } } label: { Label(Str.historyToolbarRetry.text, systemImage: "arrow.clockwise") }
                        .disabled(retryable.isEmpty)
                        .help(Str.historyToolbarRetryHelp.text)
                }
            }
            .frame(minWidth: 640, minHeight: 360)
    }

    private var table: some View {
        Table(rows, selection: $selection) {
            TableColumn(Text(verbatim: "")) { r in StatusIcon(status: ListenStatus(r)) }.width(26)
            TableColumn(Text(verbatim: Str.historyColumnTrack.text)) { r in
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.track.title).lineLimit(1)
                    Text(r.track.artist ?? "").font(.caption).foregroundStyle(UIStyle.secondaryText).lineLimit(1)
                }
            }
            TableColumn(Text(verbatim: Str.historyColumnAlbum.text)) { r in Text(r.track.album ?? "").foregroundStyle(UIStyle.secondaryText).lineLimit(1) }
            TableColumn(Text(verbatim: Str.historyColumnListened.text)) { r in
                Text(Format.whenAbsolute(r)).foregroundStyle(UIStyle.secondaryText).monospacedDigit()
            }.width(min: 120, ideal: 140)
            TableColumn(Text(verbatim: Str.historyColumnResult.text)) { r in
                Text(ListenStatus(r).label).foregroundStyle(ListenStatus(r) == .failed ? .red : .secondary)
                    .help(r.outcome ?? "")
            }.width(min: 110, ideal: 130)
        }
        .contextMenu(forSelectionType: ListenRecord.ID.self) { ids in
            let items = model.recent.filter { ids.contains($0.id) }
            if items.contains(where: { ["failed", "skipped", "held"].contains($0.state) }) {
                Button(Str.historyMenuRetry.text) { Task { for r in items { await model.retry(r.id) } } }
            }
            if let t = items.first?.track, let id = t.catalogID {
                Button(Str.historyMenuCopyID.text) { copy(id) }
            }
        }
        .overlay { if rows.isEmpty { ContentUnavailableView(model.recent.isEmpty ? Str.historyEmptyNoneTitle.text : Str.historyEmptyFilteredTitle.text,
                                                              systemImage: "music.note.list",
                                                              description: Text(model.recent.isEmpty ? Str.historyEmptyNoneMessage.text : Str.historyEmptyFilteredMessage.text)) } }
    }

    private func copy(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }
}
