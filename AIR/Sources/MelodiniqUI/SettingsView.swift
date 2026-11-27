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

/// What gets scrobbled.
struct ScrobblingSection: View {
    @Bindable var settings: AppSettings

    var body: some View {
        Section {
            Toggle(isOn: $settings.submitUnmatched) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Str.settingsUnmatchedTitle.text)
                    Text(Str.settingsUnmatchedDetail.text).font(.caption).foregroundStyle(UIStyle.secondaryText)
                }
            }
        } header: {
            Text(Str.settingsSectionScrobbling.text)
        }
    }
}

struct GeneralSettings: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions

    var body: some View {
        Form {
            ScrobblingSection(settings: settings)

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
