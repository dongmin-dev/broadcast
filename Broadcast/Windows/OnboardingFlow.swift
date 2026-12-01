import BroadcastCore
import Foundation
import Observation

@MainActor
@Observable
final class OnboardingFlow {
    enum Step: Int, CaseIterable, Comparable, Sendable {
        case welcome
        case signIn
        case calendars
        case testAlarm
        case done

        static func < (lhs: Step, rhs: Step) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    private(set) var step: Step

    @ObservationIgnored let account: AccountModel
    @ObservationIgnored let calendars: CalendarChoiceModel
    @ObservationIgnored let finalBeatOffset: TimeInterval
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let playTestAlarm: @MainActor () -> Void
    @ObservationIgnored private let onFinish: @MainActor () -> Void

    init(
        account: AccountModel,
        calendars: CalendarChoiceModel,
        settings: SettingsStore,
        finalBeatOffset: TimeInterval,
        playTestAlarm: @escaping @MainActor () -> Void = {},
        onFinish: @escaping @MainActor () -> Void = {}
    ) {
        self.account = account
        self.calendars = calendars
        self.settings = settings
        self.finalBeatOffset = finalBeatOffset
        self.playTestAlarm = playTestAlarm
        self.onFinish = onFinish
        step = Self.initialStep(hasCompletedOnboarding: settings.hasCompletedOnboarding, account: account.status,
                                needsReauthentication: account.needsReauthentication)
    }

    static func initialStep(hasCompletedOnboarding: Bool, account: AccountModel.Status,
                            needsReauthentication: Bool = false) -> Step {
        guard hasCompletedOnboarding else { return .welcome }
        switch account {
        case .signedIn: return needsReauthentication ? .signIn : .welcome
        case .notConfigured, .signedOut, .signingIn: return .signIn
        }
    }

    var canContinue: Bool {
        switch step {
        case .welcome, .testAlarm, .done: true
        case .signIn: account.hasWorkingSession
        case .calendars: calendars.loadState == .loaded && calendars.hasChoice
        }
    }

    var canGoBack: Bool { step != .welcome }

    var continueTitle: String {
        switch step {
        case .welcome: "Get Started"
        case .done: "Done"
        case .signIn, .calendars, .testAlarm: "Continue"
        }
    }

    private var stepAfterSignIn: Step {
        settings.hasCompletedOnboarding && settings.watchedCalendarIDs != nil ? .done : .calendars
    }

    func goForward() {
        guard canContinue else { return }
        switch step {
        case .welcome: step = .signIn
        case .signIn: step = stepAfterSignIn
        case .calendars:
            calendars.confirmDefaultChoice()
            step = .testAlarm
        case .testAlarm: step = .done
        case .done: finish()
        }
    }

    func goBack() {
        guard canGoBack, let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    func signIn() async {
        await account.signIn()
        if step == .signIn, account.hasWorkingSession { step = stepAfterSignIn }
    }

    func sessionEnded() {
        if step > .signIn { step = .signIn }
    }

    func stepAppeared() async {
        if step == .calendars { await calendars.load() }
    }

    func playTest() {
        playTestAlarm()
    }

    func finish() {
        settings.hasCompletedOnboarding = true
        onFinish()
    }
}

enum OnboardingCopy {
    static let welcomeTitle = "Welcome to Broadcast"
    static let welcome = """
        Broadcast plays a news theme before each online meeting on your Google Calendar, \
        timed so that its final beat lands exactly as the meeting starts.
        """

    static let signInTitle = "Sign In with Google"
    static let signIn = """
        Broadcast reads your calendars to find meetings with a video link. \
        It only asks for read-only access, and your sign-in stays in your Keychain.
        """
    static let reauthenticateTitle = "Sign In Again"
    static let reauthenticate = """
        Google no longer accepts Broadcast’s sign-in. Sign in again to keep your meeting alarms up to date.
        """
    static let notConfiguredTitle = "Google Sign-In Isn’t Set Up"
    static let notConfigured = """
        This copy of Broadcast has no Google OAuth client. Add GOOGLE_CLIENT_ID and \
        GOOGLE_CLIENT_SECRET to Config/Secrets.xcconfig as described in \
        \(GoogleSetup.guidePath), then build Broadcast again.
        """

    static let calendarsTitle = "Choose Calendars"
    static let calendars = "Broadcast plays the theme for online meetings in the calendars you choose."

    static let testAlarmTitle = "How the Alarm Works"
    static func timing(finalBeatOffset: TimeInterval) -> String {
        """
        About \(leadTimeText(finalBeatOffset)) before an online meeting, Broadcast starts the theme \
        and counts down in the menu bar. The menu bar flashes red for the last \
        \(Int(AlarmPlanner.slowFlashThreshold)) seconds, and \
        the final beat lands exactly when the meeting starts, as the menu bar shows “is live!”. \
        The theme then rings out for a few seconds.
        """
    }
    static let testAlarmHint = """
        The test plays the last \(Int(AlarmEngine.testAlarmCountdown)) seconds of the countdown, \
        ending on the final beat.
        """

    static let doneTitle = "You’re All Set"
    static let done = """
        Broadcast lives in the menu bar. Open its menu to see today’s online meetings, \
        snooze one, or mute alarms for the rest of the day. Settings has your calendars, \
        volume, and Open at Login.
        """

    static func leadTimeText(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let minutes = total / 60
        let remainder = total % 60
        var parts: [String] = []
        if minutes > 0 { parts.append("\(minutes) \(minutes == 1 ? "minute" : "minutes")") }
        if remainder > 0 || minutes == 0 { parts.append("\(remainder) \(remainder == 1 ? "second" : "seconds")") }
        return parts.joined(separator: " ")
    }
}
