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
        #if os(iOS)
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 28) {
                    introduction
                    if step == 1 {
                        GroupBox { PhoneAppleMusicSetup(accounts: accounts, showsExplanation: false) }
                    }
                    if step == 2 {
                        GroupBox { PhoneServerEditor(settings: settings, accounts: accounts) }
                    }
                    phoneActions
                }
                .frame(maxWidth: 440)
                .padding(24)
                .frame(maxWidth: .infinity)
                .frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        #else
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
        #endif
    }

    #if os(iOS)
    private var phoneActions: some View {
        VStack(spacing: 16) {
            Button(action: advance) { Text(primaryTitle).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            HStack {
                if step > 0 { Button(Str.commonBack.text) { step -= 1 }.frame(minHeight: 44) }
                Spacer()
                dots
            }
        }
    }
    #endif

    private var introduction: some View {
        VStack(spacing: 14) {
            Image(systemName: ["music.note.list", "person.badge.key.fill", "server.rack", "checkmark.seal.fill"][step])
                .font(.system(size: 38, weight: .regular)).foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text([Str.onboardingStep0Title, .onboardingStep1Title, .onboardingStep2Title, .onboardingStep3Title][step].text).font(.title2.weight(.semibold))
            Text(blurb).font(.callout).foregroundStyle(UIStyle.secondaryText).multilineTextAlignment(.center)
                .frame(maxWidth: 380).fixedSize(horizontal: false, vertical: true)
        }
        #if os(macOS)
        .padding(.horizontal, 30).padding(.top, 26)
        #endif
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

    static func completionBody(isPhone: Bool, canRun: Bool) -> Str {
        if isPhone { return canRun ? .phoneOnboardingReady : .phoneOnboardingNeedsAppleMusic }
        return canRun ? .onboardingStep3BodyReady : .onboardingStep3BodyNeedsAppleMusic
    }

    private var blurb: String {
        switch step {
        case 0: Str.onboardingStep0Body.text
        case 1: Str.onboardingStep1Body.text
        case 2:
            #if os(iOS)
            Str.phoneOnboardingServerBody.text
            #else
            Str.onboardingStep2Body.text
            #endif
        default:
            #if os(iOS)
            Self.completionBody(isPhone: true, canRun: accounts.setup.canRun).text
            #else
            Self.completionBody(isPhone: false, canRun: accounts.setup.canRun).text
            #endif
        }
    }
}
