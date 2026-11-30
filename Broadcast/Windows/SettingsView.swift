import AppKit
import SwiftUI

struct SettingsActions {
    var signIn: @MainActor () -> Void = {}
    var signOut: @MainActor () -> Void = {}
    var playTestAlarm: @MainActor () -> Void = {}
    var showWelcome: @MainActor () -> Void = {}
    var setVolume: @MainActor (Float) -> Void = { _ in }
}

struct SettingsView: View {
    let account: AccountModel
    let calendars: CalendarChoiceModel
    let loginItem: LoginItemModel
    let settings: SettingsStore
    var actions = SettingsActions()

    var body: some View {
        Form {
            Section("Google Calendar") {
                AccountRows(account: account, actions: actions)
            }
            if account.isSignedIn {
                Section("Calendars to Watch") {
                    CalendarChoiceRows(model: calendars)
                }
            }
            Section("Alarm") {
                Slider(value: Binding(get: { settings.volume }, set: { actions.setVolume($0) }),
                       in: SettingsStore.volumeRange) {
                    Text("Volume")
                } minimumValueLabel: {
                    Image(systemName: "speaker.fill").accessibilityLabel("Quieter")
                } maximumValueLabel: {
                    Image(systemName: "speaker.wave.3.fill").accessibilityLabel("Louder")
                }
                LabeledContent("Test Alarm") {
                    Button("Play Test Alarm") { actions.playTestAlarm() }
                }
            }
            Section("General") {
                Toggle("Open at Login", isOn: Binding(get: { loginItem.isEnabled }, set: { loginItem.setEnabled($0) }))
                if loginItem.needsApproval {
                    LabeledContent {
                        Button("Open Login Items Settings") { loginItem.openLoginItemsSettings() }
                    } label: {
                        Text("Allow Broadcast in Login Items")
                        Text("macOS needs your approval before Broadcast can open at login.")
                    }
                }
                if let error = loginItem.errorMessage {
                    Text(error).foregroundStyle(.secondary)
                }
                LabeledContent("Welcome Guide") {
                    Button("Show Welcome Guide") { actions.showWelcome() }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 540)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItem.refresh()
        }
        .task(id: account.isSignedIn) {
            loginItem.refresh()
            if account.isSignedIn { await calendars.load() }
        }
    }
}

private struct AccountRows: View {
    let account: AccountModel
    let actions: SettingsActions

    var body: some View {
        switch account.status {
        case .notConfigured:
            LabeledContent {
                Link("Open Setup Guide", destination: GoogleSetup.guideURL)
            } label: {
                Text("Not Set Up")
                Text("Add your OAuth client to Config/Secrets.xcconfig. See \(GoogleSetup.guidePath).")
            }
        case .signedOut:
            LabeledContent {
                Button("Sign In") { actions.signIn() }
            } label: {
                Text("Not Signed In")
                Text("Sign in to get alarms for your Google Calendar meetings.")
            }
        case .signingIn:
            LabeledContent("Signing In…") {
                ProgressView().controlSize(.small)
            }
        case .signedIn(let email) where account.needsReauthentication:
            LabeledContent {
                HStack {
                    Button("Sign Out") { actions.signOut() }
                    Button("Sign In Again") { actions.signIn() }
                }
            } label: {
                Text(email ?? "Signed in")
                Text("Google no longer accepts this sign-in.")
            }
        case .signedIn(let email):
            LabeledContent {
                Button("Sign Out") { actions.signOut() }
            } label: {
                Text("Account")
                Text(email ?? "Signed in")
            }
        }
        if let error = account.errorMessage {
            Text(error).foregroundStyle(.secondary)
        }
    }
}

#Preview {
    let settings = SettingsStore(defaults: UserDefaults(suiteName: "preview") ?? .standard)
    SettingsView(
        account: AccountModel(session: nil),
        calendars: CalendarChoiceModel(source: nil, settings: settings),
        loginItem: LoginItemModel(),
        settings: settings)
}
