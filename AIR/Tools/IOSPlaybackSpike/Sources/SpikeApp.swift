import SwiftUI

@main
struct SpikeApp: App {
    @State private var spike = Spike()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            SpikeView(spike: spike)
                .onChange(of: phase) { _, new in spike.log("scenePhase", ["phase": "\(new)"]) }
        }
    }
}

struct SpikeView: View {
    var spike: Spike
    @State private var ids = "1358549687,1866660223,6359794604,8021528906,1626304742,1626305508,1626305762,577741027,1651290199,1651286048"
    private let scenarios = ["library-song", "catalog-song", "repeat-one", "repeat-all-single", "queued-twice", "pause-seek-skip", "bg-start", "bg-end"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(spike.status).font(.footnote)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 120))], spacing: 6) {
                ForEach(scenarios, id: \.self) { name in
                    Button(name) { spike.log("marker", ["label": name]) }.buttonStyle(.borderedProminent).font(.caption)
                }
            }
            TextField("catalog IDs", text: $ids).textFieldStyle(.roundedBorder).font(.caption)
            Button("Look up IDs (exact, MusicKit)") { spike.lookup(ids.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }) }
            Button("Snapshot now") { spike.snapshot(reason: "manual") }
            Text("\(spike.lineCount) lines · \(spike.fileName)").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                Text(spike.recent.joined(separator: "\n")).font(.system(size: 9, design: .monospaced)).frame(maxWidth: .infinity, alignment: .leading)
            }
            ShareLink(item: spike.fileURL)
        }
        .padding()
    }
}
