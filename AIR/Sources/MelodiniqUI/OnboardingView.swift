import SwiftUI
import MelodiniqStrings
import MelodiniqCore

public struct OnboardingView: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    let onFinish: () -> Void
    @State private var step: Int

    public init(settings: AppSettings, accounts: any AccountsActions, initialStep: Int = 0, onFinish: @escaping () -> Void) {
        self.settings = settings; self.accounts = accounts; self.onFinish = onFinish; _step = State(initialValue: initialStep)
    }

    private let stepCount = 4

    public var body: some View {
        VStack(spacing: 0) {
            introduction

            Group {
                switch step {
                case 1: Form { AppleMusicSection(accounts: accounts) }.formStyle(.grouped).scrollContentBackground(.hidden)
                case 2: Form { ServerSection(settings: settings, accounts: accounts) }.formStyle(.grouped).scrollContentBackground(.hidden)
                default: Spacer()
                }
            }
            .frame(maxHeight: .infinity)

            Divider()
            HStack {
                dots
                Spacer()
                if step > 0 { Button(Str.commonBack.text) { step -= 1 } }
                Button(primaryTitle, action: advance)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(14)
        }
        .frame(width: 520, height: 520)
    }


    private var introduction: some View {
        VStack(spacing: 14) {
            Image(systemName: ["music.note.list", "person.badge.key.fill", "server.rack", "checkmark.seal.fill"][step])
                .font(.system(size: 38, weight: .regular)).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text([Str.onboardingStep0Title, .onboardingStep1Title, .onboardingStep2Title, .onboardingStep3Title][step].text).font(.title2.weight(.semibold))
            Text(blurb).font(.callout).foregroundStyle(UIStyle.secondaryText).multilineTextAlignment(.center)
                .frame(maxWidth: 380).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 30).padding(.top, 26)
    }


    private var dots: some View {
        HStack(spacing: 6) { ForEach(0..<stepCount, id: \.self) { Circle().fill($0 == step ? Color.accentColor : Color.secondary.opacity(0.3)).frame(width: 7, height: 7) } }
            .accessibilityHidden(true)
    }

    private var primaryTitle: String {
        step == stepCount - 1 ? Str.onboardingButtonStart.text : (step == 0 ? Str.onboardingButtonGetStarted.text : Str.commonContinue.text)
    }

    private func advance() {
        if step == stepCount - 1 { settings.finishedOnboarding = true; onFinish() } else { step += 1 }
    }

    static func completionBody(canRun: Bool) -> Str {
        canRun ? .onboardingStep3BodyReady : .onboardingStep3BodyNeedsAppleMusic
    }

    private var blurb: String {
        switch step {
        case 0: Str.onboardingStep0Body.text
        case 1: Str.onboardingStep1Body.text
        case 2:
            Str.onboardingStep2Body.text
        default:
            Self.completionBody(canRun: accounts.setup.canRun).text
        }
    }
}
