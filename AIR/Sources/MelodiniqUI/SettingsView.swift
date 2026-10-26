import SwiftUI
import MelodiniqStrings
import MelodiniqCore

public enum SettingsTab: String, Hashable, Sendable { case general, accounts }

public struct SettingsView: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    @State private var tab: SettingsTab

    let previewServerResult: ServerCheck?

    /// With no `initialTab`, opens on the pane last shown.
    public init(settings: AppSettings, accounts: any AccountsActions, initialTab: SettingsTab? = nil, previewServerResult: ServerCheck? = nil) {
        self.settings = settings; self.accounts = accounts; self.previewServerResult = previewServerResult
        _tab = State(initialValue: initialTab ?? SettingsTab(rawValue: settings.settingsPane) ?? .general)
    }

    public var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(settings: settings, accounts: accounts)
                .tabItem { Label(Str.settingsTabGeneral.text, systemImage: "gearshape") }.tag(SettingsTab.general)
            AccountsSettings(settings: settings, accounts: accounts, previewServerResult: previewServerResult)
                .tabItem { Label(Str.settingsTabAccounts.text, systemImage: "person.crop.circle") }.tag(SettingsTab.accounts)
        }
        .frame(width: 540)
        .onChange(of: tab) { settings.settingsPane = tab.rawValue }
    }
}

extension View {
    /// A grouped form that is as tall as its content. A Form is a scroll view with no height of its own, so the Settings window
    /// kept one fixed height: the Accounts pane was cut off and General left empty space (seen on the real window, not the harness).
    func settingsPane() -> some View {
        formStyle(.grouped).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
    }
}

/// What gets scrobbled. Catch-up is shown only where it exists (the iPhone).
struct ScrobblingSection: View {
    @Bindable var settings: AppSettings
    let showsCatchUp: Bool
    var accounts: (any AccountsActions)?

    var body: some View {
        Section {
            Toggle(isOn: $settings.submitUnmatched) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Str.settingsUnmatchedTitle.text)
                    Text(Str.settingsUnmatchedDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                }
            }
            if showsCatchUp {
                Toggle(isOn: $settings.catchUpEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Str.settingsCatchUpTitle.text)
                        Text(Str.settingsCatchUpDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                    }
                }
                // Only catch-up listens are checked, so the option exists only while catch-up is on.
                if settings.catchUpEnabled {
                    Toggle(isOn: $settings.checkOtherScrobblers) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Str.settingsOtherScrobblersTitle.text)
                            Text(Str.settingsOtherScrobblersDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                        }
                    }
                    if settings.checkOtherScrobblers {
                        if let accounts { OtherScrobblersStatus(settings: settings, accounts: accounts) }
                        DisclosureGroup(Str.settingsOtherScrobblersAdvanced.text) {
                            VStack(alignment: .leading, spacing: 4) {
                                TextField(Str.settingsOtherScrobblersUsername.text, text: $settings.otherScrobblersUser)
                                    .autocorrectionDisabled()
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    #endif
                                Text(Str.settingsOtherScrobblersUsernameDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                                Picker(Str.settingsOtherScrobblersWait.text, selection: $settings.otherScrobblersWaitMinutes) {
                                    ForEach(AppSettings.otherScrobblersWaitChoices, id: \.self) { Text(Str.settingsOtherScrobblersWaitMinutes.with($0)).tag($0) }
                                }
                                .padding(.top, 6)
                                Text(Str.settingsOtherScrobblersWaitDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                            }
                        }
                    }
                }
            }
        } header: {
            Text(Str.settingsSectionScrobbling.text)
        } footer: {
            if showsCatchUp { Text(Str.settingsCatchUpFooter.text).font(.caption).foregroundStyle(UIStyle.secondaryText) }
        }
    }
}

/// Whose listens the check reads, or why it can't. Re-run when the server or the typed username changes (after a pause, not per keystroke).
struct OtherScrobblersStatus: View {
    let settings: AppSettings
    let accounts: any AccountsActions
    var font: Font = .caption
    @State private var result: ServerCheck?

    var body: some View {
        HStack(spacing: 6) {
            if let result {
                Image(systemName: result.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill").foregroundStyle(result.ok ? .green : .orange)
                Text(result.message).font(font).foregroundStyle(UIStyle.secondaryText)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: "\(settings.listenBrainzURL)|\(settings.otherScrobblersUser)") {
            result = nil
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            let r = await accounts.testOtherScrobblers()
            if !Task.isCancelled { result = r }
        }
    }
}

struct GeneralSettings: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions

    var body: some View {
        Form {
            ScrobblingSection(settings: settings, showsCatchUp: false)

            Section {
                Toggle(Str.settingsLoginTitle.text, isOn: Binding(get: { accounts.launchAtLogin }, set: { accounts.launchAtLogin = $0 }))            } header: { Text(Str.settingsSectionSystem.text) }
        }
        .settingsPane()
    }
}

struct AccountsSettings: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    var previewServerResult: ServerCheck?

    var body: some View {
        Form {
            AppleMusicSection(accounts: accounts)
            ServerSection(settings: settings, accounts: accounts, initialResult: previewServerResult)
        }
        .settingsPane()
    }
}
