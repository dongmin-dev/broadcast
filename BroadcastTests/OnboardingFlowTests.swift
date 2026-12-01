import BroadcastCore
import Foundation
import Testing
@testable import Broadcast

@MainActor
@Suite("Onboarding flow")
struct OnboardingFlowTests {
    let storage = TestDefaults()
    let session = FakeAccountSession()
    let source = FakeCalendarSource()
    let settings: SettingsStore
    let account: AccountModel
    let calendars: CalendarChoiceModel
    private let log = Log()

    final class Log {
        var testAlarms = 0
        var finished = 0
    }

    init() {
        settings = storage.makeStore()
        account = AccountModel(session: session)
        calendars = CalendarChoiceModel(source: source, settings: settings)
        source.setCalendars(.success([calendar("me", "Me", primary: true), calendar("team", "Team")]))
    }

    func makeFlow(account: AccountModel? = nil) -> OnboardingFlow {
        let log = log
        return OnboardingFlow(
            account: account ?? self.account, calendars: calendars, settings: settings, finalBeatOffset: 90.09,
            playTestAlarm: { log.testAlarms += 1 }, onFinish: { log.finished += 1 })
    }

    @Test func firstLaunchWalksThroughEveryStep() async {
        let flow = makeFlow()
        #expect(flow.step == .welcome)
        #expect(flow.continueTitle == "Get Started")
        #expect(!flow.canGoBack)

        flow.goForward()
        #expect(flow.step == .signIn)
        #expect(!flow.canContinue)
        flow.goForward()
        #expect(flow.step == .signIn)

        await flow.signIn()
        #expect(flow.step == .calendars)
        #expect(!flow.canContinue)
        await flow.stepAppeared()
        #expect(flow.canContinue)
        #expect(calendars.watchedIDs == ["me", "team"])

        flow.goForward()
        #expect(settings.watchedCalendarIDs == ["me", "team"])
        #expect(flow.step == .testAlarm)
        flow.playTest()
        #expect(log.testAlarms == 1)

        flow.goForward()
        #expect(flow.step == .done)
        #expect(flow.continueTitle == "Done")
        flow.goForward()
        #expect(log.finished == 1)
        #expect(settings.hasCompletedOnboarding)
    }

    @Test func choosingNoCalendarBlocksContinue() async {
        let flow = makeFlow()
        flow.goForward()
        await flow.signIn()
        await flow.stepAppeared()
        calendars.setWatched(false, calendarID: "me")
        calendars.setWatched(false, calendarID: "team")
        #expect(!flow.canContinue)
    }

    @Test func notConfiguredStaysOnSignIn() async {
        let flow = makeFlow(account: AccountModel(session: nil))
        flow.goForward()
        await flow.signIn()
        #expect(flow.step == .signIn)
        #expect(!flow.canContinue)
    }

    @Test func aFailedSignInStaysOnSignIn() async {
        session.signInResult = .failure(.browserUnavailable)
        let flow = makeFlow()
        flow.goForward()
        await flow.signIn()
        #expect(flow.step == .signIn)
        #expect(account.errorMessage != nil)
    }

    @Test func signingInAgainAfterExpirySkipsStraightToDone() async {
        settings.hasCompletedOnboarding = true
        settings.watchedCalendarIDs = ["me"]
        let flow = makeFlow()
        #expect(flow.step == .signIn)
        await flow.signIn()
        #expect(flow.step == .done)
    }

    @Test func aNewAccountChoosesCalendarsAgain() async {
        settings.hasCompletedOnboarding = true
        settings.watchedCalendarIDs = nil
        let flow = makeFlow()
        await flow.signIn()
        #expect(flow.step == .calendars)
    }

    @Test func aRejectedSessionStartsAtSignInAndOnlyContinuesAfterSigningInAgain() async {
        settings.hasCompletedOnboarding = true
        settings.watchedCalendarIDs = ["me"]
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let account = AccountModel(session: session)
        account.sessionWasRejected(by: .eventSync)
        let flow = makeFlow(account: account)
        #expect(flow.step == .signIn)
        #expect(!flow.canContinue)
        await flow.signIn()
        #expect(session.signInCalls == 1)
        #expect(flow.step == .done)
    }

    @Test func losingTheSessionReturnsAnOpenFlowToSignIn() async {
        let flow = makeFlow()
        flow.goForward()
        await flow.signIn()
        #expect(flow.step == .calendars)
        session.expireSession()
        account.reload()
        calendars.reset()
        flow.sessionEnded()
        #expect(flow.step == .signIn)
        #expect(!flow.canContinue)
    }

    @Test func losingTheSessionLeavesWelcomeAlone() {
        let flow = makeFlow()
        flow.sessionEnded()
        #expect(flow.step == .welcome)
    }

    @Test func reopeningWhileSignedInStartsAtWelcome() {
        #expect(OnboardingFlow.initialStep(hasCompletedOnboarding: true, account: .signedIn(email: nil)) == .welcome)
        #expect(OnboardingFlow.initialStep(hasCompletedOnboarding: false, account: .signedOut) == .welcome)
        #expect(OnboardingFlow.initialStep(hasCompletedOnboarding: true, account: .signedOut) == .signIn)
        #expect(OnboardingFlow.initialStep(hasCompletedOnboarding: true, account: .notConfigured) == .signIn)
    }

    @Test func backGoesOneStepBack() async {
        let flow = makeFlow()
        flow.goForward()
        await flow.signIn()
        flow.goBack()
        #expect(flow.step == .signIn)
        #expect(flow.canContinue)
        flow.goBack()
        #expect(flow.step == .welcome)
        flow.goBack()
        #expect(flow.step == .welcome)
    }

    @Test func timingCopyPutsTheFinalBeatOnTheStart() {
        let copy = OnboardingCopy.timing(finalBeatOffset: 90.09)
        #expect(copy.contains("About 1 minute 30 seconds before"))
        #expect(copy.contains("final beat lands exactly when the meeting starts"))
        #expect(copy.contains("last 8 seconds"))
        #expect(copy.contains("rings out"))
        #expect(!copy.contains("ends when"))
        #expect(OnboardingCopy.welcome.contains("final beat lands exactly as the meeting starts"))
        #expect(OnboardingCopy.testAlarmHint.contains("last 10 seconds"))
        #expect(OnboardingCopy.notConfigured.contains("docs/google-oauth-setup.md"))
    }

    @Test func leadTimeText() {
        #expect(OnboardingCopy.leadTimeText(90.09) == "1 minute 30 seconds")
        #expect(OnboardingCopy.leadTimeText(60) == "1 minute")
        #expect(OnboardingCopy.leadTimeText(125) == "2 minutes 5 seconds")
        #expect(OnboardingCopy.leadTimeText(1) == "1 second")
    }
}
