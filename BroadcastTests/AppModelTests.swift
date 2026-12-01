import BroadcastCore
import Foundation
import GoogleCalendarKit
import Testing
@testable import Broadcast

@MainActor
@Suite("Sign-in to alarm, end to end with fakes")
struct AppModelTests {
    let storage = TestDefaults()
    let session = FakeAccountSession()
    let source = FakeCalendarSource()
    let audio = FakeAlarmAudio()
    let timer = FakeAlarmTimer()
    let clock = TestClock(TestDates.date(9, 0))
    private let log = Log()

    final class Log {
        var signInNeeded = 0
        var changes = 0
    }

    let standupStart = TestDates.date(10, 0)

    init() {
        source.setCalendars(.success([
            calendar("me@example.com", "Me", primary: true),
            calendar("team", "Team"),
            calendar("holidays", "Holidays", selected: false),
        ]))
    }

    func makeModel() -> AppModel {
        let clock = clock
        let model = AppModel(
            settings: storage.makeStore(), session: session, source: source, audio: audio, timer: timer,
            now: { clock.now }, calendar: { TestDates.calendar }, monotonicNow: { clock.uptime })
        let log = log
        model.onSignInNeeded = { log.signInNeeded += 1 }
        model.onChange = { log.changes += 1 }
        return model
    }

    func makeFlow(_ model: AppModel) -> OnboardingFlow {
        OnboardingFlow(account: model.account, calendars: model.calendars, settings: model.settings,
                       finalBeatOffset: audio.finalBeatOffset, playTestAlarm: { model.engine.startTestAlarm() })
    }

    var todaysEvents: [GoogleCalendarEvent] {
        [
            makeEvent("standup", calendarID: "me@example.com", iCalUID: "standup@google.com", title: "Standup",
                      start: standupStart),
            makeEvent("standup", calendarID: "team", iCalUID: "standup@google.com", title: "Standup",
                      start: standupStart),
            makeEvent("lunch", calendarID: "me@example.com", title: "Lunch", start: TestDates.date(12, 0),
                      conferenceURL: nil),
            makeEvent("skip", calendarID: "me@example.com", title: "Declined", start: TestDates.date(11, 0),
                      status: .declined),
        ]
    }

    @Test func firstLaunchSignInChooseCalendarsAndTheAlarmPlays() async throws {
        let model = makeModel()
        model.start()
        #expect(log.signInNeeded == 1)
        #expect(model.menuModel().notice == .signedOut)
        #expect(source.eventsRequests.isEmpty)

        let flow = makeFlow(model)
        flow.goForward()
        source.enqueueEvents(.success(todaysEvents))
        await flow.signIn()
        #expect(flow.step == .calendars)
        await model.sync.finishPendingRefresh()
        #expect(model.settings.accountDataOwner == "me@example.com")

        await flow.stepAppeared()
        #expect(model.calendars.watchedIDs == ["me@example.com", "team"])
        model.calendars.setWatched(false, calendarID: "team")
        flow.goForward()
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.last?.calendarIDs == ["me@example.com"])

        flow.playTest()
        #expect(model.engine.display.text == "Test Alarm in 0:10")
        model.engine.stopSound()
        #expect(!model.engine.isPlaying)
        #expect(model.engine.display.text == "Test Alarm in 0:10")
        clock.advance(AlarmEngine.testAlarmCountdown + AlarmEngine.minimumTestRingOut)
        timer.fire()
        #expect(model.engine.display == .idle)
        flow.goForward()
        flow.goForward()
        #expect(model.settings.hasCompletedOnboarding)

        let menu = model.menuModel()
        #expect(menu.notice == nil)
        #expect(menu.meetings.map(\.title) == ["Standup"])

        let delay = try #require(timer.delay)
        let windowOpens = standupStart.addingTimeInterval(-audio.finalBeatOffset)
        #expect(abs(delay - windowOpens.timeIntervalSince(clock.now)) < 0.01)

        clock.now = windowOpens
        timer.fire()
        #expect(audio.plays.last == 0)
        #expect(model.engine.display.text == "Standup in 1:31")
        #expect(model.menuModel().isPlaying)

        let stopsBeforeTheBeat = audio.stops
        let remaining = standupStart.timeIntervalSince(clock.now)
        clock.now = standupStart
        audio.audiblePosition += remaining
        timer.fire()
        #expect(model.engine.display.text == "Standup is live!")
        #expect(audio.stops == stopsBeforeTheBeat)
        #expect(model.engine.isPlaying)
    }

    @Test func aSnoozeFromTheMenuSilencesThatMeeting() async throws {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        source.enqueueEvents(.success(todaysEvents))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()
        let standup = try #require(model.menuModel().meetings.first)
        model.engine.toggleSnooze(meetingID: standup.id)
        clock.now = standupStart.addingTimeInterval(-30)
        timer.fire()
        #expect(audio.plays.isEmpty)
        #expect(model.engine.display.text == nil)
        #expect(model.menuModel().meetings.first?.isSnoozed == true)
    }

    @Test func anotherAccountAfterAnExpiredSessionAndARelaunchStartsClean() async {
        session.isSignedIn = true
        session.accountEmail = "a@example.com"
        source.setCalendars(.success([calendar("a@example.com", "A", primary: true)]))
        source.enqueueEvents(.success([makeEvent("a-only", calendarID: "a@example.com", title: "A's Meeting",
                                                 start: standupStart)]))
        let first = makeModel()
        first.start()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["a@example.com"]
        #expect(first.settings.cachedMeetings.count == 1)

        session.expireSession()
        let relaunched = makeModel()
        relaunched.start()
        #expect(relaunched.sync.meetings.map(\.title) == ["A's Meeting"])

        session.signInResult = .success("b@example.com")
        source.enqueueEvents(.failure(.offline))
        await relaunched.account.signIn()
        #expect(relaunched.sync.meetings.isEmpty)
        #expect(relaunched.settings.cachedMeetings.isEmpty)
        #expect(relaunched.settings.watchedCalendarIDs == nil)
        #expect(relaunched.settings.accountDataOwner == "b@example.com")
        await relaunched.sync.finishPendingRefresh()
        #expect(relaunched.menuModel().meetings.isEmpty)
    }

    @Test func theSameAccountSigningBackInKeepsItsChoiceAndMeetings() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["me@example.com"]

        session.expireSession()
        let relaunched = makeModel()
        relaunched.start()
        source.enqueueEvents(.failure(.offline))
        await relaunched.account.signIn()
        await relaunched.sync.finishPendingRefresh()
        #expect(relaunched.settings.watchedCalendarIDs == ["me@example.com"])
        #expect(relaunched.sync.meetings.map(\.title).contains("Standup"))
    }

    @Test func aRejectedSessionCanBeSignedInAgainFromTheMenu() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.hasCompletedOnboarding = true
        model.settings.watchedCalendarIDs = ["me@example.com"]
        source.enqueueEvents(.failure(.unauthorized))
        model.start()
        await model.sync.finishPendingRefresh()
        #expect(model.menuModel().notice == .signedOut)
        #expect(model.account.needsReauthentication)

        let flow = makeFlow(model)
        #expect(flow.step == .signIn)
        #expect(!flow.canContinue)
        source.enqueueEvents(.success(todaysEvents))
        await flow.signIn()
        await model.sync.finishPendingRefresh()
        #expect(flow.step == .done)
        #expect(model.menuModel().notice == nil)
        #expect(!model.account.needsReauthentication)
        #expect(model.menuModel().meetings.map(\.title) == ["Standup"])
    }

    @Test func newMeetingsReachTheMenuEvenWhenTheAlarmStaysIdle() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com"]
        source.enqueueEvents(.success([]), .success(todaysEvents))
        model.start()
        await model.sync.finishPendingRefresh()
        let before = log.changes
        model.handle(.dayChanged)
        await model.sync.finishPendingRefresh()
        #expect(log.changes > before + 1)
        #expect(model.menuModel().meetings.map(\.title) == ["Standup"])
        #expect(model.engine.display == .idle)
    }

    @Test func signingOutForgetsTheAccountsData() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        source.enqueueEvents(.success(todaysEvents))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()
        model.settings.watchedCalendarIDs = ["me@example.com"]

        await model.signOut()
        #expect(model.sync.meetings.isEmpty)
        #expect(model.settings.cachedMeetings.isEmpty)
        #expect(model.settings.watchedCalendarIDs == nil)
        #expect(model.settings.accountDataOwner == nil)
        #expect(model.menuModel().notice == .signedOut)
        #expect(log.signInNeeded == 1)
    }

    @Test func notConfiguredStillRunsAndPointsAtTheGuide() {
        let model = AppModel(settings: storage.makeStore(), session: nil, source: nil, audio: audio, timer: timer,
                             now: { [clock] in clock.now })
        model.onSignInNeeded = { [log] in log.signInNeeded += 1 }
        model.start()
        #expect(model.menuModel().notice == .notConfigured)
        #expect(log.signInNeeded == 1)
        model.engine.startTestAlarm()
        #expect(model.engine.display.text == "Test Alarm in 0:10")
    }

    @Test func aClockChangeRefreshesEvenRightAfterARefresh() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com"]
        model.start()
        await model.sync.finishPendingRefresh()
        model.menuWillOpen()
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.count == 1)
        model.handle(.clockChanged)
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.count == 2)
    }

    @Test func volumeReachesTheAudio() {
        let model = makeModel()
        model.setVolume(0.3)
        #expect(audio.volume == 0.3)
        #expect(storage.makeStore().volume == 0.3)
    }

    @Test func signingOutForgetsMeetingsBeforeGoogleConfirmsRevocation() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        source.enqueueEvents(.success(todaysEvents))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()
        #expect(!model.sync.meetings.isEmpty)

        var seenWhileRevoking: (meetings: Int, cached: Int, owner: String?)?
        let storage = storage
        session.whileRevokingAtGoogle = {
            let relaunched = storage.makeStore()
            seenWhileRevoking = (model.sync.meetings.count, relaunched.cachedMeetings.count, relaunched.accountDataOwner)
        }
        await model.signOut()
        #expect(seenWhileRevoking?.meetings == 0)
        #expect(seenWhileRevoking?.cached == 0)
        #expect(seenWhileRevoking?.owner == nil)
    }

    @Test func aFailedLocalSignOutKeepsTheAccountWorking() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        session.signOutError = .keychain(-25300)
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com"]
        model.start()
        await model.sync.finishPendingRefresh()
        source.enqueueEvents(.success(todaysEvents))
        await model.signOut()
        await model.sync.finishPendingRefresh()
        #expect(model.account.isSignedIn)
        #expect(model.settings.accountDataOwner == "me@example.com")
        #expect(model.menuModel().meetings.map(\.title) == ["Standup"])
    }

    @Test func aFailedLocalSignOutKeepsTheCalendarChoiceSnoozesAndMeetingsEvenOffline() async throws {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        session.signOutError = .keychain(-25300)
        source.enqueueEvents(.success(todaysEvents))
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com", "team"]
        model.start()
        await model.sync.finishPendingRefresh()
        let standup = try #require(model.menuModel().meetings.first)
        model.engine.toggleSnooze(meetingID: standup.id)
        source.enqueueEvents(.failure(.offline))
        await model.signOut()
        #expect(model.settings.watchedCalendarIDs == ["me@example.com", "team"])
        #expect(model.settings.alarmSettings.isSnoozed(standup.id))
        #expect(model.sync.meetings.map(\.title).contains("Standup"))
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.last?.calendarIDs == ["me@example.com", "team"])
        #expect(model.menuModel().meetings.first?.isSnoozed == true)
    }

    @Test func aRefreshWhileAnotherAccountIsSigningInNeverReachesTheOldAccountsCache() async {
        session.isSignedIn = true
        session.accountEmail = "a@example.com"
        source.setCalendars(.success([calendar("a@example.com", "A", primary: true)]))
        source.enqueueEvents(.success([makeEvent("a", calendarID: "a@example.com", title: "A's Meeting",
                                                 start: standupStart)]))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()
        #expect(model.settings.cachedMeetings.map(\.title) == ["A's Meeting"])

        source.enqueueEvents(.success([makeEvent("b", calendarID: "b@example.com", title: "B's Meeting",
                                                 start: standupStart)]))
        session.signInResult = .success("b@example.com")
        var requestsWhileSigningIn = 0
        let source = source
        session.afterInstallingNewAccount = {
            model.handle(.didWake)
            model.handle(.networkAvailable)
            await model.sync.finishPendingRefresh()
            requestsWhileSigningIn = source.eventsRequests.count - 1
            #expect(model.settings.cachedMeetings.map(\.title) == ["A's Meeting"])
            #expect(model.settings.accountDataOwner == "a@example.com")
        }
        await model.account.signIn()
        #expect(requestsWhileSigningIn == 0)
        await model.sync.finishPendingRefresh()
        #expect(model.settings.accountDataOwner == "b@example.com")
        #expect(model.settings.cachedMeetings.map(\.title) == ["B's Meeting"])
    }

    @Test func aCancelledSignInResumesSyncingTheCurrentAccount() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com"]
        model.start()
        await model.sync.finishPendingRefresh()
        let before = source.eventsRequests.count
        session.signInResult = .failure(.signInCancelled)
        await model.account.signIn()
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.count == before + 1)
        model.handle(.didWake)
        await model.sync.finishPendingRefresh()
        #expect(source.eventsRequests.count == before + 2)
    }

    @Test func aSessionRejectedAgainAfterSigningInAgainStillOffersSignInAgain() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = ["me@example.com"]
        source.enqueueEvents(.failure(.unauthorized))
        model.start()
        await model.sync.finishPendingRefresh()
        #expect(model.account.needsReauthentication)

        source.enqueueEvents(.failure(.unauthorized))
        await model.account.signIn()
        await model.sync.finishPendingRefresh()
        #expect(model.account.needsReauthentication)
        #expect(model.menuModel().notice == .signedOut)
        #expect(OnboardingFlow.initialStep(hasCompletedOnboarding: true, account: model.account.status,
                                           needsReauthentication: model.account.needsReauthentication) == .signIn)
    }

    @Test func anotherAccountStartsWithoutTheOldAccountsSnoozesAndDecisions() async throws {
        session.isSignedIn = true
        session.accountEmail = "a@example.com"
        source.enqueueEvents(.success(todaysEvents))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()
        let standup = try #require(model.menuModel().meetings.first)
        clock.now = standupStart.addingTimeInterval(-30)
        model.engine.evaluate()
        #expect(model.settings.plannerState.decision(for: standup.id) == .sound)
        model.engine.toggleSnooze(meetingID: standup.id)
        model.engine.setMutedForRestOfToday(true)
        model.setVolume(0.4)

        session.signInResult = .success("b@example.com")
        source.enqueueEvents(.success([makeEvent("b-sync", calendarID: "b@example.com", iCalUID: "b-sync@google.com",
                                                 title: "B's Sync", start: standupStart)]))
        let releaseBsFetch = Gate()
        source.duringNextEventsFetch { await releaseBsFetch.wait() }
        await model.account.signIn()
        #expect(!model.settings.alarmSettings.isSnoozed(standup.id))
        #expect(model.settings.alarmSettings.alarmsEnabled)
        #expect(model.engine.isMutedForToday)
        #expect(model.settings.volume == 0.4)
        let freshStateSeeingOnlyTheKeptSettings = AlarmPlanner.presentation(
            meetings: [], now: clock.now, beatOffset: audio.finalBeatOffset, duration: audio.duration,
            settings: model.settings.alarmSettings, state: AlarmPlannerState()).state
        #expect(model.settings.plannerState == freshStateSeeingOnlyTheKeptSettings)
        #expect(model.settings.plannerState != AlarmPlannerState())

        releaseBsFetch.open()
        await model.sync.finishPendingRefresh()
        #expect(model.menuModel().meetings.map(\.title) == ["B's Sync"])
        #expect(model.settings.plannerState.decision(for: standup.id) == nil)
        #expect(storage.makeStore().plannerState.decision(for: standup.id) == nil)
    }

    @Test func accountsWithoutAKnownEmailNeverShareData() async {
        session.isSignedIn = true
        session.accountEmail = nil
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["me@example.com"]
        #expect(!first.sync.meetings.isEmpty)

        let relaunchedSameSession = makeModel()
        relaunchedSameSession.start()
        await relaunchedSameSession.finishPendingOwnershipWork()
        #expect(!relaunchedSameSession.sync.meetings.isEmpty)
        #expect(relaunchedSameSession.settings.watchedCalendarIDs == ["me@example.com"])
        await relaunchedSameSession.sync.finishPendingRefresh()

        session.expireSession()
        let relaunched = makeModel()
        relaunched.start()
        session.signInResult = .success(nil)
        source.enqueueEvents(.failure(.offline))
        await relaunched.account.signIn()
        #expect(relaunched.sync.meetings.isEmpty)
        #expect(relaunched.settings.cachedMeetings.isEmpty)
        #expect(relaunched.settings.watchedCalendarIDs == nil)
    }

    @Test func aRefreshQueuedBehindAFetchNeverRunsDuringSignIn() async {
        session.isSignedIn = true
        session.accountEmail = "a@example.com"
        source.setCalendars(.success([calendar("a@example.com", "A", primary: true)]))
        let aMeeting = makeEvent("a", calendarID: "a@example.com", title: "A's Meeting", start: standupStart)
        source.enqueueEvents(.success([aMeeting]))
        let model = makeModel()
        model.start()
        await model.sync.finishPendingRefresh()

        let fetchStarted = Gate()
        let releaseFetch = Gate()
        source.duringNextEventsFetch {
            fetchStarted.open()
            await releaseFetch.wait()
        }
        source.enqueueEvents(.success([aMeeting]), .success([makeEvent("b", calendarID: "b@example.com",
                                                                       title: "B's Meeting", start: standupStart)]))
        model.handle(.didWake)
        await fetchStarted.wait()
        model.handle(.networkAvailable)

        session.signInResult = .success("b@example.com")
        let source = source
        var seenDuringSignIn: (requests: Int, cached: [String], owner: String?)?
        session.afterInstallingNewAccount = {
            releaseFetch.open()
            await model.sync.finishPendingRefresh()
            seenDuringSignIn = (source.eventsRequests.count, model.settings.cachedMeetings.map(\.title),
                                model.settings.accountDataOwner)
        }
        await model.account.signIn()
        #expect(seenDuringSignIn?.requests == 2)
        #expect(seenDuringSignIn?.cached == ["A's Meeting"])
        #expect(seenDuringSignIn?.owner == "a@example.com")
        await model.sync.finishPendingRefresh()
        #expect(model.settings.accountDataOwner == "b@example.com")
        #expect(model.settings.cachedMeetings.map(\.title) == ["B's Meeting"])
    }

    @Test func anEmailLearnedLaterKeepsTheSessionsChoiceSnoozesAndMeetings() async throws {
        session.signInResult = .success(nil)
        let model = makeModel()
        model.start()
        source.enqueueEvents(.success(todaysEvents))
        await model.account.signIn()
        await model.sync.finishPendingRefresh()
        await model.finishPendingOwnershipWork()
        #expect(model.settings.accountDataOwner == AccountDataOwnership.provisionalOwner(sessionID: session.sessionID))
        model.calendars.setWatched(true, calendarID: "team")
        await model.sync.finishPendingRefresh()
        let watched = model.settings.watchedCalendarIDs
        let standup = try #require(model.menuModel().meetings.first)
        model.engine.toggleSnooze(meetingID: standup.id)

        session.accountEmail = "me@example.com"
        model.handle(.didWake)
        await model.sync.finishPendingRefresh()
        await model.finishPendingOwnershipWork()
        #expect(model.account.email == "me@example.com")
        #expect(model.settings.accountDataOwner == "me@example.com")
        #expect(model.settings.watchedCalendarIDs == watched)
        #expect(model.settings.alarmSettings.isSnoozed(standup.id))
        #expect(model.menuModel().meetings.first?.isSnoozed == true)
    }

    @Test func anEmailLearnedBeforeARelaunchKeepsTheSameSessionsData() async throws {
        session.isSignedIn = true
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["me@example.com"]
        let standup = try #require(first.menuModel().meetings.first)
        first.engine.toggleSnooze(meetingID: standup.id)
        #expect(first.settings.accountDataOwner == AccountDataOwnership.provisionalOwner(sessionID: session.sessionID))

        session.accountEmail = "me@example.com"
        source.enqueueEvents(.failure(.offline))
        let relaunched = makeModel()
        relaunched.start()
        await relaunched.finishPendingOwnershipWork()
        await relaunched.sync.finishPendingRefresh()
        #expect(relaunched.settings.accountDataOwner == "me@example.com")
        #expect(relaunched.settings.watchedCalendarIDs == ["me@example.com"])
        #expect(relaunched.settings.alarmSettings.isSnoozed(standup.id))
        #expect(relaunched.sync.meetings.map(\.title).contains("Standup"))
    }

    @Test func anEmailFromAnotherCredentialSessionStartsClean() async throws {
        session.isSignedIn = true
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["me@example.com"]

        session.sessionID = "replaced-session"
        session.accountEmail = "me@example.com"
        source.enqueueEvents(.failure(.offline))
        let relaunched = makeModel()
        relaunched.start()
        await relaunched.finishPendingOwnershipWork()
        await relaunched.sync.finishPendingRefresh()
        #expect(relaunched.settings.accountDataOwner == "me@example.com")
        #expect(relaunched.settings.watchedCalendarIDs == nil)
        #expect(relaunched.sync.meetings.isEmpty)
    }

    @Test func anExpiredSessionSeenByTheCalendarPickerIsShownWithoutWatchedCalendars() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = []
        model.start()
        await model.sync.finishPendingRefresh()
        #expect(!model.account.needsReauthentication)

        source.setCalendars(.failure(.unauthorized))
        await model.calendars.load()
        #expect(model.account.needsReauthentication)
        #expect(model.account.isSignedIn)

        source.setCalendars(.success([calendar("me@example.com", "Me", primary: true)]))
        await model.calendars.load()
        #expect(!model.account.needsReauthentication)
    }

    @Test func aReplacementCredentialWithoutAnEmailDoesNotInheritTheProvisionalData() async throws {
        session.isSignedIn = true
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()
        first.settings.watchedCalendarIDs = ["me@example.com"]
        let standup = try #require(first.menuModel().meetings.first)
        first.engine.toggleSnooze(meetingID: standup.id)

        session.sessionID = "replaced-session"
        source.enqueueEvents(.failure(.offline))
        let relaunched = makeModel()
        relaunched.start()
        await relaunched.finishPendingOwnershipWork()
        await relaunched.sync.finishPendingRefresh()
        #expect(relaunched.settings.watchedCalendarIDs == nil)
        #expect(!relaunched.settings.alarmSettings.isSnoozed(standup.id))
        #expect(relaunched.sync.meetings.isEmpty)
        #expect(relaunched.settings.accountDataOwner
                == AccountDataOwnership.provisionalOwner(sessionID: "replaced-session"))

        session.accountEmail = "other@example.com"
        source.enqueueEvents(.success([]))
        relaunched.handle(.didWake)
        await relaunched.sync.finishPendingRefresh()
        await relaunched.finishPendingOwnershipWork()
        #expect(relaunched.settings.accountDataOwner == "other@example.com")
        #expect(relaunched.settings.watchedCalendarIDs == nil)
    }

    @Test func anotherSessionsCachedAlarmNeverStartsBeforeOwnershipIsChecked() async {
        session.isSignedIn = true
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()
        #expect(first.sync.meetings.map(\.title).contains("Standup"))

        clock.now = standupStart.addingTimeInterval(-30)
        session.sessionID = "replaced-session"
        source.enqueueEvents(.failure(.offline))
        let playsBefore = audio.plays.count
        let relaunched = makeModel()
        relaunched.start()
        #expect(relaunched.engine.meetings.isEmpty)
        #expect(relaunched.engine.display == .idle)
        await relaunched.finishPendingOwnershipWork()
        await relaunched.sync.finishPendingRefresh()
        #expect(audio.plays.count == playsBefore)
        #expect(relaunched.engine.meetings.isEmpty)
        #expect(relaunched.engine.display == .idle)
    }

    @Test func theSameSessionsCachedAlarmStartsOnceOwnershipIsConfirmed() async {
        session.isSignedIn = true
        source.enqueueEvents(.success(todaysEvents))
        let first = makeModel()
        first.start()
        await first.finishPendingOwnershipWork()
        await first.sync.finishPendingRefresh()

        clock.now = standupStart.addingTimeInterval(-30)
        source.enqueueEvents(.failure(.offline))
        let relaunched = makeModel()
        relaunched.start()
        await relaunched.finishPendingOwnershipWork()
        #expect(relaunched.engine.meetings.map(\.title).contains("Standup"))
        #expect(relaunched.engine.display.text == "Standup in 0:30")
    }

    @Test func aRefreshWithNothingToFetchKeepsAPickerReportedExpiry() async {
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let model = makeModel()
        model.settings.watchedCalendarIDs = []
        model.start()
        await model.sync.finishPendingRefresh()
        source.setCalendars(.failure(.unauthorized))
        await model.calendars.load()
        #expect(model.account.needsReauthentication)

        model.handle(.didWake)
        await model.sync.finishPendingRefresh()
        #expect(model.account.needsReauthentication)
    }
}
