import SwiftUI
import MelodiniqCore
import MelodiniqUI

@main
struct MelodiniqPhoneApp: App {
    @State private var controller = PhoneController()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            PhoneRoot(controller: controller)
                .task { await controller.start() }
                .onChange(of: phase) { _, new in if new == .active { Task { await controller.becameActive() } } }
        }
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
