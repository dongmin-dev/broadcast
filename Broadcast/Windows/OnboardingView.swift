import SwiftUI

struct OnboardingView: View {
    let flow: OnboardingFlow

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.horizontal, 32)
                .padding(.top, 28)
            Divider()
            HStack {
                if flow.canGoBack {
                    Button("Back") { flow.goBack() }
                }
                Spacer()
                Button(flow.continueTitle) { flow.goForward() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!flow.canContinue)
            }
            .controlSize(.large)
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .frame(width: 500, height: 420)
        .task(id: flow.step) { await flow.stepAppeared() }
    }

    @ViewBuilder private var content: some View {
        switch flow.step {
        case .welcome:
            StepHeader(symbol: StatusItemRenderer.symbolName, title: OnboardingCopy.welcomeTitle,
                       message: OnboardingCopy.welcome)
        case .signIn:
            SignInStep(account: flow.account) { Task { await flow.signIn() } }
        case .calendars:
            VStack(spacing: 12) {
                StepHeader(symbol: "calendar", title: OnboardingCopy.calendarsTitle, message: OnboardingCopy.calendars)
                Form { CalendarChoiceRows(model: flow.calendars) }
                    .formStyle(.grouped)
                    .scrollContentBackground(.hidden)
            }
        case .testAlarm:
            VStack(spacing: 16) {
                StepHeader(symbol: "bell.and.waves.left.and.right", title: OnboardingCopy.testAlarmTitle,
                           message: OnboardingCopy.timing(finalBeatOffset: flow.finalBeatOffset))
                Button("Play Test Alarm") { flow.playTest() }
                Text(OnboardingCopy.testAlarmHint)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .done:
            StepHeader(symbol: "checkmark.circle", title: OnboardingCopy.doneTitle, message: OnboardingCopy.done)
        }
    }
}

private struct StepHeader: View {
    let symbol: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 40))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.bold())
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct SignInStep: View {
    let account: AccountModel
    let signIn: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            switch account.status {
            case .notConfigured:
                StepHeader(symbol: "exclamationmark.triangle", title: OnboardingCopy.notConfiguredTitle,
                           message: OnboardingCopy.notConfigured)
                Link("Open Setup Guide", destination: GoogleSetup.guideURL)
            case .signedOut:
                StepHeader(symbol: "person.crop.circle", title: OnboardingCopy.signInTitle,
                           message: OnboardingCopy.signIn)
                Button("Sign In with Google", action: signIn)
            case .signingIn:
                StepHeader(symbol: "person.crop.circle", title: OnboardingCopy.signInTitle,
                           message: "Finish signing in in your browser, then come back here.")
                ProgressView().controlSize(.small)
            case .signedIn where account.needsReauthentication:
                StepHeader(symbol: "person.crop.circle.badge.exclamationmark",
                           title: OnboardingCopy.reauthenticateTitle, message: OnboardingCopy.reauthenticate)
                Button("Sign In with Google", action: signIn)
            case .signedIn(let email):
                StepHeader(symbol: "person.crop.circle.badge.checkmark", title: "Signed In",
                           message: email.map { "Broadcast is connected to \($0)." }
                               ?? "Broadcast is connected to your Google account.")
            }
            if let error = account.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

#Preview {
    let settings = SettingsStore(defaults: UserDefaults(suiteName: "preview") ?? .standard)
    OnboardingView(flow: OnboardingFlow(
        account: AccountModel(session: nil),
        calendars: CalendarChoiceModel(source: nil, settings: settings),
        settings: settings,
        finalBeatOffset: 90.09))
}
