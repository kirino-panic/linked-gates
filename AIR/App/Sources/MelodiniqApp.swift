import SwiftUI
import MelodiniqCore
import MelodiniqUI
import MelodiniqStrings

@main
struct MelodiniqApp: App {
    @State private var controller = AppController()

    var body: some Scene {
        MenuBarExtra {
            MenuBarRoot(controller: controller)
        } label: {
            MenuBarLabel(controller: controller)
        }
        .menuBarExtraStyle(.window)

        Window(Str.historyWindowTitle.text, id: "history") {
            HistoryView(model: controller.model)
        }
        .defaultSize(width: 780, height: 460)
        .windowToolbarStyle(.unified(showsTitle: false))

        Settings {
            SettingsView(settings: controller.settings, accounts: controller)
        }
    }
}

/// The menu-bar icon. It is on screen from launch, so its task is where startup work runs.
private struct MenuBarLabel: View {
    let controller: AppController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Image(systemName: controller.menuBarSymbol)
            .task {
                await controller.start()
                // Developer aids: `--open-history` / `--open-settings` show that window at launch (used to screenshot the real thing).
                if CommandLine.arguments.contains("--open-history") { controller.bringToFront(); openWindow(id: "history") }
                if CommandLine.arguments.contains("--open-settings") { controller.bringToFront(); openSettings() }
            }
    }
}

private struct MenuBarRoot: View {
    let controller: AppController
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        MenuBarContent(
            model: controller.model,
            setupMessage: controller.setupMessage,
            onOpenHistory: { controller.bringToFront(); openWindow(id: "history") },
            onOpenSettings: { controller.bringToFront(); openSettings() },
            onQuit: { NSApp.terminate(nil) })
    }
}
