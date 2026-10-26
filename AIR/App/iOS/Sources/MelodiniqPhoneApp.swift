import SwiftUI
import MelodiniqCore
import MelodiniqUI
import MelodiniqStrings

@main
struct MelodiniqPhoneApp: App {
    @State private var controller = PhoneController()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if let preview = PreviewLaunch.current {
                PreviewRoot(launch: preview)
            } else {
                realRoot
            }
            #else
            realRoot
            #endif
        }
    }

    private var realRoot: some View {
        PhoneRoot(controller: controller)
            .task { await controller.start() }
            .onChange(of: phase) { _, new in if new == .active { Task { await controller.becameActive() } } }
    }
}

private struct PhoneRoot: View {
    let controller: PhoneController

    var body: some View {
        PhoneRootView(model: controller.model, settings: controller.settings, accounts: controller, setupMessage: controller.setupMessage)
            .fullScreenCover(isPresented: Binding(get: { !controller.settings.finishedOnboarding }, set: { _ in })) {
                OnboardingView(settings: controller.settings, accounts: controller, onFinish: {})
            }
    }
}

#if DEBUG
/// Developer aid: `-previewScreens YES` shows sample data with mock accounts instead of the real engine, so every screen can be
/// screenshot in the Simulator, which has no Apple Music account and no playback. `-previewTab 0|1|2` picks the tab,
/// `-previewOnboarding 0…3` shows that onboarding step, `-previewState playing|paused|empty|denied` the Now Playing state.
/// `-previewSettingsPage apple|server|catchup` opens a settings detail page with mock accounts.
private struct PreviewLaunch {
    let tab: Int, onboardingStep: Int?, state: String, settingsPage: String?

    static var current: PreviewLaunch? {
        let d = UserDefaults.standard
        guard d.bool(forKey: "previewScreens") else { return nil }
        return PreviewLaunch(tab: d.integer(forKey: "previewTab"),
                             onboardingStep: d.object(forKey: "previewOnboarding") == nil ? nil : d.integer(forKey: "previewOnboarding"),
                             state: d.string(forKey: "previewState") ?? "playing",
                             settingsPage: d.string(forKey: "previewSettingsPage"))
    }
}

private struct PreviewRoot: View {
    let launch: PreviewLaunch
    @State private var settings: AppSettings = {
        let s = AppSettings(defaults: UserDefaults(suiteName: "melodiniq.preview")!)
        s.listenBrainzURL = "https://listens.example.com"; s.catchUpEnabled = true
        return s
    }()
    @State private var accounts = MockAccounts()

    private var model: EngineModel {
        switch launch.state {
        case "paused": PreviewData.model(nowPlaying: PreviewData.playing(played: 12, isPlaying: false))
        case "empty": PreviewData.model(nowPlaying: nil, records: [])
        case "denied": PreviewData.model(status: .unavailable(Str.sourceSystemPlayerDenied.text), nowPlaying: nil, records: [])
        default: PreviewData.model()
        }
    }

    var body: some View {
        if let step = launch.onboardingStep {
            OnboardingView(settings: settings, accounts: accounts, initialStep: step, onFinish: {})
        } else if let page = launch.settingsPage {
            PhoneSettingsPreview(settings: settings, accounts: accounts, page: page)
        } else {
            PhoneRootView(model: model, settings: settings, accounts: accounts,
                          setupMessage: launch.state == "empty" ? Str.phoneSetupNeedsAppleMusic.text : nil, initialTab: launch.tab)
        }
    }
}
#endif
