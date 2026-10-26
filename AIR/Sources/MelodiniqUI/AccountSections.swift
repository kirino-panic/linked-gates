import SwiftUI
import MelodiniqStrings
import MelodiniqCore

/// Status is carried by the icon's colour; the words stay in a label colour (HIG: labels), as a long green or red line is hard to read.
struct StatusLabel: View {
    let ok: Bool, yes: String, no: String
    var body: some View {
        Label {
            Text(ok ? yes : no).foregroundStyle(UIStyle.secondaryText)
        } icon: {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle.dashed").foregroundStyle(ok ? Color.green : Color.secondary)
        }
        .labelStyle(.titleAndIcon)
    }
}

struct AppleMusicSection: View {
    let accounts: any AccountsActions
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        Section {
            #if os(iOS)
            StatusLabel(ok: accounts.setup.signedInToAppleMusic, yes: Str.accountsAppleNativeConnected.text, no: Str.accountsAppleNativeNotConnected.text)
            connectButton
            #else
            LabeledContent(Str.accountsAppleAccountLabel.text) {
                HStack {
                    StatusLabel(ok: accounts.setup.signedInToAppleMusic, yes: Str.accountsAppleNativeConnected.text, no: Str.accountsAppleNativeNotConnected.text)
                    connectButton
                }
            }
            #endif
            if let message {
                Label {
                    Text(message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                .font(.callout).frame(maxWidth: .infinity, alignment: .leading)
            }
        } header: {
            Text(Str.accountsAppleHeader.text)
        } footer: {
            Text(Str.accountsAppleFooter.text)
                .font(.caption).foregroundStyle(UIStyle.secondaryText)
                .multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
    private var connectButton: some View {
        Button(accounts.setup.signedInToAppleMusic ? Str.accountsAppleNativeReconnect.text : Str.accountsAppleNativeConnect.text) {
            busy = true
            Task { message = await accounts.connectAppleMusic(); busy = false }
        }
        .disabled(busy)
    }
}

struct ServerSection: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    @State private var token = ""
    @State private var testResult: ServerCheck?
    @State private var testing = false

    init(settings: AppSettings, accounts: any AccountsActions, initialResult: ServerCheck? = nil) {
        self.settings = settings; self.accounts = accounts; _testResult = State(initialValue: initialResult)
    }

    private var isPlainHTTP: Bool { URL(string: settings.listenBrainzURL)?.scheme?.lowercased() == "http" }

    var body: some View {
        Section {
            #if os(iOS)
            // An iOS form shows a text field's label only as its placeholder, so the field lost its name once a URL was typed.
            VStack(alignment: .leading, spacing: 8) {
                Text(Str.accountsServerUrlLabel.text)
                TextField(Str.accountsServerUrlLabel.text, text: $settings.listenBrainzURL, prompt: Text(Str.accountsServerUrlPrompt.text))
                    .textContentType(.URL).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                    .foregroundStyle(UIStyle.secondaryText)
            }
            #else
            TextField(Str.accountsServerUrlLabel.text, text: $settings.listenBrainzURL, prompt: Text(Str.accountsServerUrlPrompt.text))
                .textContentType(.URL).autocorrectionDisabled()
            #endif
            if isPlainHTTP, let host = settings.serverHost {
                Toggle(isOn: $settings.allowPlainHTTP) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Str.accountsServerHttpTitle.with(host))
                        Text(Str.accountsServerHttpDetail.text)
                            .font(.caption).foregroundStyle(UIStyle.secondaryText)
                    }
                }
            }
            #if os(iOS)
            VStack(alignment: .leading, spacing: 8) {
                Text(Str.accountsServerTokenLabel.text)
                tokenField
            }
            Button(Str.commonSave.text, action: saveToken).disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
            #else
            LabeledContent(Str.accountsServerTokenLabel.text) {
                HStack {
                    tokenField
                    Button(Str.commonSave.text, action: saveToken).disabled(token.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            #endif
            LabeledContent(Str.accountsServerConnectionLabel.text) {
                HStack {
                    if testing { ProgressView().controlSize(.small) }
                    Button(Str.commonTest.text) { testing = true; Task { testResult = await accounts.testServer(); testing = false } }
                        .disabled(testing || !accounts.setup.hasServerConfig)
                }
            }
            // The full message gets its own wrapped, selectable line: a clipped error is useless. Only the icon is coloured.
            if let testResult {
                Label {
                    Text(testResult.message).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: testResult.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(testResult.ok ? Color.green : Color.red)
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } header: {
            Text(Str.accountsServerHeader.text)
        }
    }
    private var tokenField: some View {
        SecureField(Str.accountsServerTokenLabel.text, text: $token, prompt: Text(accounts.setup.hasServerConfig ? Str.accountsServerTokenSaved.text : Str.accountsServerTokenPaste.text))
            .labelsHidden()
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
    }

    private func saveToken() {
        Task { testResult = await accounts.saveListenBrainzToken(token); token = "" }
    }

}
