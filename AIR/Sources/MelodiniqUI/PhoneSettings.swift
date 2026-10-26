#if os(iOS)
import SwiftUI
import MelodiniqCore
import MelodiniqStrings

/// Phone settings use drill-down pages so account setup and catch-up details don't compete on one long form.
struct PhoneSettingsView: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions

    var body: some View {
        NavigationStack {
            Form {
                Section(Str.settingsTabAccounts.text) {
                    NavigationLink {
                        Form { PhoneAppleMusicSection(accounts: accounts) }
                            .navigationTitle(Str.accountsAppleHeader.text).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        accountRow(Str.accountsAppleHeader.text, value: accounts.setup.signedInToAppleMusic ? Str.accountsAppleNativeConnected.text : Str.accountsAppleNativeNotConnected.text)
                    }
                    NavigationLink {
                        PhoneServerEditor(settings: settings, accounts: accounts, inForm: true)
                            .navigationTitle(Str.accountsServerHeader.text).navigationBarTitleDisplayMode(.inline)
                    } label: {
                        accountRow(Str.accountsServerHeader.text, value: accounts.setup.hasServerConfig ? Str.phoneSettingsConfigured.text : Str.phoneSettingsNotConfigured.text)
                    }
                }
                Section(Str.settingsSectionScrobbling.text) {
                    VStack(alignment: .leading, spacing: 8) {
                        Toggle(Str.settingsUnmatchedTitle.text, isOn: $settings.submitUnmatched)
                        PhoneSettingsNote(text: Str.settingsUnmatchedDetail.text)
                    }.padding(.vertical, 4)
                    NavigationLink {
                        PhoneCatchUpSettings(settings: settings, accounts: accounts)
                    } label: {
                        accountRow(Str.phoneSettingsCatchUp.text, value: settings.catchUpEnabled ? Str.phoneSettingsOn.text : Str.phoneSettingsOff.text)
                    }
                }
            }
            .navigationTitle(Str.phoneTabSettings.text)
        }
    }

    private func accountRow(_ title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.body).foregroundStyle(Color.primary)
            PhoneSettingsNote(text: value)
        }.padding(.vertical, 4)
    }
}

struct PhoneSettingsNote: View {
    let text: String
    var body: some View {
        Text(text).font(.subheadline).foregroundStyle(UIStyle.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct PhoneAppleMusicSection: View {
    let accounts: any AccountsActions
    var body: some View {
        Section {
            PhoneAppleMusicSetup(accounts: accounts)
        }
    }
}

/// Shared by the focused settings page and the centered onboarding card.
struct PhoneAppleMusicSetup: View {
    let accounts: any AccountsActions
    var showsExplanation = true
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StatusLabel(ok: accounts.setup.signedInToAppleMusic, yes: Str.accountsAppleNativeConnected.text, no: Str.accountsAppleNativeNotConnected.text)
                .font(.body)
            if showsExplanation { PhoneSettingsNote(text: Str.phoneAppleDescription.text) }
            Button {
                busy = true
                Task { message = await accounts.connectAppleMusic(); busy = false }
            } label: {
                Text(accounts.setup.signedInToAppleMusic ? Str.phoneAppleReconnect.text : Str.phoneAppleConnect.text)
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.bordered).disabled(busy)
            if busy { ProgressView().frame(maxWidth: .infinity) }
            if let message { PhoneSettingsNote(text: message).textSelection(.enabled) }
        }.padding(.vertical, 4)
    }
}

struct PhoneServerEditor: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    var inForm = false
    @State private var token = ""
    @State private var busy = false
    @State private var result: ServerCheck?

    var body: some View {
        if inForm {
            Form {
                Section(Str.accountsServerUrlLabel.text) {
                    urlField
                    httpOption
                }
                Section(Str.accountsServerTokenLabel.text) {
                    if accounts.setup.hasServerConfig {
                        Label(Str.phoneServerTokenStored.text, systemImage: "checkmark.circle")
                    }
                    tokenField
                    saveButton
                    PhoneSettingsNote(text: Str.phoneServerTokenDetail.text)
                }
                Section {
                    testButton
                    resultMessage
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(Str.accountsServerUrlLabel.text).font(.subheadline.weight(.semibold))
                    urlField.textFieldStyle(.roundedBorder)
                }
                httpOption
                VStack(alignment: .leading, spacing: 8) {
                    Text(Str.accountsServerTokenLabel.text).font(.subheadline.weight(.semibold))
                    tokenField.textFieldStyle(.roundedBorder)
                }
                saveButton.buttonStyle(.bordered).frame(maxWidth: .infinity)
                resultMessage
            }
        }
    }

    private var urlField: some View {
        TextField(Str.accountsServerUrlLabel.text, text: $settings.listenBrainzURL, prompt: Text(Str.accountsServerUrlPrompt.text))
            .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .font(.body).foregroundStyle(Color.primary)
    }

    private var tokenField: some View {
        SecureField(Str.accountsServerTokenLabel.text, text: $token, prompt: Text(accounts.setup.hasServerConfig ? Str.phoneServerReplaceToken.text : Str.accountsServerTokenPaste.text))
            .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body)
    }

    @ViewBuilder private var httpOption: some View {
        if URL(string: settings.listenBrainzURL)?.scheme?.lowercased() == "http", let host = settings.serverHost {
            VStack(alignment: .leading, spacing: 8) {
                Toggle(Str.accountsServerHttpTitle.with(host), isOn: $settings.allowPlainHTTP)
                PhoneSettingsNote(text: Str.accountsServerHttpDetail.text)
            }
        }
    }

    private var saveButton: some View {
        Button {
            busy = true
            Task {
                result = await accounts.saveListenBrainzToken(token)
                token = ""
                busy = false
            }
        } label: {
            Text(Str.phoneServerSaveToken.text).frame(maxWidth: .infinity, alignment: inForm ? .leading : .center).frame(minHeight: 32)
        }
        .disabled(busy || token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private var testButton: some View {
        Button(Str.phoneServerTestConnection.text) {
            busy = true
            Task { result = await accounts.testServer(); busy = false }
        }.disabled(busy || !accounts.setup.hasServerConfig)
    }

    @ViewBuilder private var resultMessage: some View {
        if busy { ProgressView().frame(maxWidth: .infinity) }
        if let result {
            Label {
                PhoneSettingsNote(text: result.message).textSelection(.enabled)
            } icon: {
                Image(systemName: result.ok ? "checkmark.circle" : "exclamationmark.triangle")
                    .foregroundStyle(result.ok ? Color.green : Color.orange)
            }
        }
    }
}

struct PhoneCatchUpSettings: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions

    var body: some View {
        Form {
            Section {
                Toggle(Str.settingsCatchUpTitle.text, isOn: $settings.catchUpEnabled)
                PhoneSettingsNote(text: Str.settingsCatchUpDetail.text)
                PhoneSettingsNote(text: Str.settingsCatchUpFooter.text)
            }
            if settings.catchUpEnabled {
                Section(Str.phoneSettingsDuplicateCheck.text) {
                    Toggle(Str.settingsOtherScrobblersTitle.text, isOn: $settings.checkOtherScrobblers)
                    PhoneSettingsNote(text: Str.settingsOtherScrobblersDetail.text)
                    if settings.checkOtherScrobblers {
                        OtherScrobblersStatus(settings: settings, accounts: accounts, font: .subheadline)
                        NavigationLink(Str.settingsOtherScrobblersAdvanced.text) {
                            advanced
                        }
                    }
                }
            }
        }
        .navigationTitle(Str.phoneSettingsCatchUp.text).navigationBarTitleDisplayMode(.inline)
    }

    private var advanced: some View {
        Form {
            Section(Str.settingsOtherScrobblersUsername.text) {
                TextField(Str.settingsOtherScrobblersUsername.text, text: $settings.otherScrobblersUser)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                PhoneSettingsNote(text: Str.settingsOtherScrobblersUsernameDetail.text)
            }
            Section {
                Picker(Str.settingsOtherScrobblersWait.text, selection: $settings.otherScrobblersWaitMinutes) {
                    ForEach(AppSettings.otherScrobblersWaitChoices, id: \.self) { Text(Str.settingsOtherScrobblersWaitMinutes.with($0)).tag($0) }
                }
                PhoneSettingsNote(text: Str.settingsOtherScrobblersWaitDetail.text)
            }
        }
        .navigationTitle(Str.settingsOtherScrobblersAdvanced.text).navigationBarTitleDisplayMode(.inline)
    }
}
#if DEBUG
/// Simulator-only entry points into the real settings pages, using mock accounts supplied by the app shell.
public struct PhoneSettingsPreview: View {
    let settings: AppSettings
    let accounts: any AccountsActions
    let page: String

    public init(settings: AppSettings, accounts: any AccountsActions, page: String) {
        self.settings = settings; self.accounts = accounts; self.page = page
    }

    public var body: some View {
        NavigationStack {
            switch page {
            case "apple":
                Form { PhoneAppleMusicSection(accounts: accounts) }
                    .navigationTitle(Str.accountsAppleHeader.text).navigationBarTitleDisplayMode(.inline)
            case "catchup": PhoneCatchUpSettings(settings: settings, accounts: accounts)
            default:
                PhoneServerEditor(settings: settings, accounts: accounts, inForm: true)
                    .navigationTitle(Str.accountsServerHeader.text).navigationBarTitleDisplayMode(.inline)
            }
        }
    }
}
#endif
#endif
