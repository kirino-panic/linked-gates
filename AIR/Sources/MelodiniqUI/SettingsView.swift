import SwiftUI
import MelodiniqStrings
import MelodiniqCore

public enum SettingsTab: Hashable, Sendable { case general, accounts }

public struct SettingsView: View {
    @Bindable var settings: AppSettings
    let accounts: any AccountsActions
    @State private var tab: SettingsTab

    let previewServerResult: ServerCheck?

    public init(settings: AppSettings, accounts: any AccountsActions, initialTab: SettingsTab = .general, previewServerResult: ServerCheck? = nil) {
        self.settings = settings; self.accounts = accounts; _tab = State(initialValue: initialTab); self.previewServerResult = previewServerResult
    }

    public var body: some View {
        TabView(selection: $tab) {
            GeneralSettings(settings: settings, accounts: accounts)
                .tabItem { Label(Str.settingsTabGeneral.text, systemImage: "gearshape") }.tag(SettingsTab.general)
            AccountsSettings(settings: settings, accounts: accounts, previewServerResult: previewServerResult)
                .tabItem { Label(Str.settingsTabAccounts.text, systemImage: "person.crop.circle") }.tag(SettingsTab.accounts)
        }
        .frame(width: 540)
        .scenePadding()
    }
}

/// What gets scrobbled. Catch-up is shown only where it exists (the iPhone).
struct ScrobblingSection: View {
    @Bindable var settings: AppSettings
    let showsCatchUp: Bool

    var body: some View {
        Section {
            Toggle(isOn: $settings.submitUnmatched) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(Str.settingsUnmatchedTitle.text)
                    Text(Str.settingsUnmatchedDetail.text).font(.caption).foregroundStyle(.secondary)
                }
            }
            if showsCatchUp {
                Toggle(isOn: $settings.catchUpEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Str.settingsCatchUpTitle.text)
                        Text(Str.settingsCatchUpDetail.text).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text(Str.settingsSectionScrobbling.text)
        } footer: {
            if showsCatchUp { Text(Str.settingsCatchUpFooter.text).font(.caption).foregroundStyle(.secondary) }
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
                Toggle(Str.settingsLoginTitle.text, isOn: Binding(get: { accounts.launchAtLogin }, set: { accounts.launchAtLogin = $0 }))
            } header: { Text(Str.settingsSectionSystem.text) }
        }
        .formStyle(.grouped)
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
        .formStyle(.grouped)
    }
}
