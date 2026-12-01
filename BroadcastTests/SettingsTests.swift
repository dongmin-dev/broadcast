import BroadcastCore
import Foundation
import GoogleCalendarKit
import Testing
@testable import Broadcast

@MainActor
@Suite("Settings persistence")
struct SettingsStoreTests {
    let storage = TestDefaults()

    @Test func freshDefaults() {
        let store = storage.makeStore()
        #expect(store.alarmSettings == AlarmSettings())
        #expect(store.plannerState == AlarmPlannerState())
        #expect(store.watchedCalendarIDs == nil)
        #expect(store.volume == 1)
        #expect(!store.hasCompletedOnboarding)
        #expect(store.cachedMeetings.isEmpty)
    }

    @Test func everythingSurvivesARelaunch() {
        let store = storage.makeStore()
        var alarm = AlarmSettings()
        alarm.alarmsEnabled = false
        alarm.muteRestOfDay(now: TestDates.date(9, 0), calendar: TestDates.calendar)
        alarm.toggleSnooze("cal/standup_20261130")
        store.alarmSettings = alarm
        store.plannerState = AlarmPlanner.presentation(
            meetings: [makeMeeting("a", start: TestDates.date(10, 0))], now: TestDates.date(9, 59),
            beatOffset: 90, duration: 95).state
        store.watchedCalendarIDs = ["me", "team"]
        store.volume = 0.4
        store.hasCompletedOnboarding = true
        let meeting = Meeting(id: "a", title: "Standup", start: TestDates.date(10, 0), end: TestDates.date(10, 30),
                              isDeclinedBySelf: true, conferenceURL: URL(string: "https://meet.google.com/x"),
                              location: "Room", notes: "Notes")
        store.cachedMeetings = [meeting]

        let reloaded = storage.makeStore()
        #expect(reloaded.alarmSettings == alarm)
        #expect(reloaded.alarmSettings.mutedThrough == TestDates.date(0, 0, day: 31))
        #expect(reloaded.plannerState == store.plannerState)
        #expect(reloaded.plannerState.decision(for: "a") == .sound)
        #expect(reloaded.watchedCalendarIDs == ["me", "team"])
        #expect(reloaded.volume == 0.4)
        #expect(reloaded.hasCompletedOnboarding)
        #expect(reloaded.cachedMeetings == [meeting])
    }

    @Test func anEmptyCalendarChoiceIsNotTheSameAsNoChoice() {
        let store = storage.makeStore()
        store.watchedCalendarIDs = []
        #expect(storage.makeStore().watchedCalendarIDs == [])
        store.watchedCalendarIDs = nil
        #expect(storage.makeStore().watchedCalendarIDs == nil)
    }

    @Test func volumeIsClamped() {
        let store = storage.makeStore()
        store.volume = 3
        #expect(store.volume == 1)
        store.volume = -1
        #expect(store.volume == 0)
        store.volume = .nan
        #expect(store.volume == 1)
    }

    @Test func theAccountOwningTheDataSurvivesARelaunch() {
        let store = storage.makeStore()
        store.accountDataOwner = "me@example.com"
        #expect(storage.makeStore().accountDataOwner == "me@example.com")
        store.accountDataOwner = nil
        #expect(storage.makeStore().accountDataOwner == nil)
    }

    @Test func upgradingKeepsAlarmsOffAndTodaysMute() {
        storage.defaults.set(false, forKey: SettingsStore.Key.legacyAlarmsEnabled)
        storage.defaults.set(TestDates.date(0, 0), forKey: SettingsStore.Key.legacyMutedDay)
        let store = SettingsStore(defaults: storage.defaults, now: TestDates.date(9, 0), calendar: TestDates.calendar)
        #expect(!store.alarmSettings.alarmsEnabled)
        #expect(store.alarmSettings.mutedThrough == TestDates.date(0, 0, day: 31))
        #expect(storage.defaults.object(forKey: SettingsStore.Key.legacyAlarmsEnabled) == nil)
        #expect(storage.defaults.object(forKey: SettingsStore.Key.legacyMutedDay) == nil)
        #expect(storage.makeStore().alarmSettings == store.alarmSettings)
    }

    @Test func upgradingDropsAMuteFromAnEarlierDay() {
        storage.defaults.set(TestDates.date(0, 0, day: 29), forKey: SettingsStore.Key.legacyMutedDay)
        let store = SettingsStore(defaults: storage.defaults, now: TestDates.date(9, 0), calendar: TestDates.calendar)
        #expect(store.alarmSettings == AlarmSettings())
    }

    @Test func legacyKeysDoNotOverrideNewSettings() {
        var saved = AlarmSettings()
        saved.alarmsEnabled = true
        storage.makeStore().alarmSettings = saved
        storage.defaults.set(false, forKey: SettingsStore.Key.legacyAlarmsEnabled)
        #expect(storage.makeStore().alarmSettings.alarmsEnabled)
    }

    @Test func unreadableDataFallsBackToDefaults() {
        storage.defaults.set(Data("not json".utf8), forKey: SettingsStore.Key.alarmSettings)
        storage.defaults.set(Data("[1,2".utf8), forKey: SettingsStore.Key.cachedMeetings)
        let store = storage.makeStore()
        #expect(store.alarmSettings == AlarmSettings())
        #expect(store.cachedMeetings.isEmpty)
    }
}

@MainActor
@Suite("Account")
struct AccountModelTests {
    @Test func notConfiguredWithoutASession() {
        let account = AccountModel(session: nil)
        #expect(account.status == .notConfigured)
        #expect(!account.isConfigured)
        #expect(!account.isSignedIn)
    }

    @Test func notConfiguredWhenTheBundleHasNoClientID() {
        #expect(GoogleSetup.configuration(bundle: Bundle(for: FakeAccountSession.self)) == nil)
    }

    @Test func signInAndOutReportAccountChanges() async {
        let session = FakeAccountSession()
        let account = AccountModel(session: session)
        var changes: [AccountModel.SignedInAccount?] = []
        account.onAccountChange = { changes.append($0) }
        #expect(account.status == .signedOut)

        await account.signIn()
        #expect(account.status == .signedIn(email: "me@example.com"))
        #expect(account.email == "me@example.com")

        await account.signOut()
        #expect(account.status == .signedOut)
        #expect(changes == [.init(email: "me@example.com"), nil])
    }

    @Test func switchingAccountsIsReported() async {
        let session = FakeAccountSession()
        session.isSignedIn = true
        session.accountEmail = "old@example.com"
        let account = AccountModel(session: session)
        var changes: [AccountModel.SignedInAccount?] = []
        account.onAccountChange = { changes.append($0) }
        session.signInResult = .success("new@example.com")
        await account.signIn()
        #expect(changes == [.init(email: "new@example.com")])
    }

    @Test func failedSignInShowsAMessageButCancellingDoesNot() async {
        let session = FakeAccountSession()
        let account = AccountModel(session: session)
        session.signInResult = .failure(.missingScopes(["calendar"]))
        await account.signIn()
        #expect(account.status == .signedOut)
        #expect(account.errorMessage?.contains("permissions") == true)

        session.signInResult = .failure(.signInCancelled)
        await account.signIn()
        #expect(account.errorMessage == nil)
    }

    @Test func aRejectedSessionAsksToSignInAgain() async {
        let session = FakeAccountSession()
        session.isSignedIn = true
        session.accountEmail = "me@example.com"
        let account = AccountModel(session: session)
        var changes: [AccountModel.SignedInAccount?] = []
        account.onAccountChange = { changes.append($0) }

        account.sessionWasRejected()
        #expect(account.isSignedIn)
        #expect(account.needsReauthentication)
        #expect(!account.hasWorkingSession)

        await account.signIn()
        #expect(!account.needsReauthentication)
        #expect(account.hasWorkingSession)
        #expect(changes == [.init(email: "me@example.com")])
    }

    @Test func aRejectionClearsWhenSyncWorksAgainOrTheSessionEnds() {
        let session = FakeAccountSession()
        session.isSignedIn = true
        let account = AccountModel(session: session)
        account.sessionWasRejected()
        account.sessionWasAccepted()
        #expect(!account.needsReauthentication)
        account.sessionWasRejected()
        session.expireSession()
        account.reload()
        #expect(!account.needsReauthentication)
        account.sessionWasRejected()
        #expect(!account.needsReauthentication)
    }

    @Test func anExpiredSessionIsNoticedOnReload() {
        let session = FakeAccountSession()
        session.isSignedIn = true
        let account = AccountModel(session: session)
        var changes: [AccountModel.SignedInAccount?] = []
        account.onAccountChange = { changes.append($0) }
        session.expireSession()
        account.reload()
        #expect(account.status == .signedOut)
        #expect(changes == [nil])
        account.reload()
        #expect(changes == [nil])
    }
}

@MainActor
@Suite("Open at Login")
struct LoginItemModelTests {
    struct Failure: Error {}

    @Test func registersAndUnregisters() {
        let service = FakeLoginItemService()
        let model = LoginItemModel(service: service)
        #expect(!model.isEnabled)
        model.setEnabled(true)
        #expect(model.isEnabled)
        #expect(!model.needsApproval)
        model.setEnabled(false)
        #expect(!model.isEnabled)
    }

    @Test func approvalIsSurfaced() {
        let service = FakeLoginItemService()
        service.statusAfterRegister = .requiresApproval
        let model = LoginItemModel(service: service)
        model.setEnabled(true)
        #expect(model.isEnabled)
        #expect(model.needsApproval)
    }

    @Test func refreshPicksUpApprovalGivenInSystemSettings() {
        let service = FakeLoginItemService()
        service.statusAfterRegister = .requiresApproval
        let model = LoginItemModel(service: service)
        model.setEnabled(true)
        #expect(model.needsApproval)
        service.status = .enabled
        model.refresh()
        #expect(!model.needsApproval)
        #expect(model.isEnabled)
    }

    @Test func registrationErrorsAreShown() {
        let service = FakeLoginItemService()
        service.registerError = Failure()
        let model = LoginItemModel(service: service)
        model.setEnabled(true)
        #expect(!model.isEnabled)
        #expect(model.errorMessage != nil)
    }
}

@MainActor
@Suite("Calendar choice")
struct CalendarChoiceModelTests {
    let storage = TestDefaults()
    let source = FakeCalendarSource()

    @Test func defaultChoiceUntilTheUserChanges() async {
        let settings = storage.makeStore()
        source.setCalendars(.success([calendar("me", "Me", primary: true), calendar("team", "Team"),
                                      calendar("holidays", "Holidays", selected: false)]))
        let model = CalendarChoiceModel(source: source, settings: settings)
        var changes = 0
        model.onChange = { changes += 1 }
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.watchedIDs == ["me", "team"])
        #expect(settings.watchedCalendarIDs == nil)

        model.setWatched(true, calendarID: "holidays")
        model.setWatched(false, calendarID: "team")
        #expect(settings.watchedCalendarIDs == ["me", "holidays"])
        #expect(changes == 2)
    }

    @Test func confirmingTheDefaultSavesIt() async {
        let settings = storage.makeStore()
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        let model = CalendarChoiceModel(source: source, settings: settings)
        model.confirmDefaultChoice()
        #expect(settings.watchedCalendarIDs == nil)
        await model.load()
        model.confirmDefaultChoice()
        #expect(settings.watchedCalendarIDs == ["me"])
    }

    @Test func aSecondViewKeepsLoadingWhenTheFirstIsCancelled() async {
        let model = CalendarChoiceModel(source: source, settings: storage.makeStore())
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        let (started, startedSignal) = AsyncStream<Void>.makeStream()
        let (release, releaseSignal) = AsyncStream<Void>.makeStream()
        source.duringNextCalendarsFetch {
            startedSignal.yield()
            for await _ in release { break }
        }
        let first = Task { await model.load() }
        for await _ in started { break }
        let second = Task { await model.load() }
        first.cancel()
        releaseSignal.yield()
        await second.value
        #expect(model.loadState == .loaded)
        #expect(model.calendars.map(\.id) == ["me"])
    }

    @Test func loadingAgainPicksUpNewCalendars() async {
        let model = CalendarChoiceModel(source: source, settings: storage.makeStore())
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        await model.load()
        source.setCalendars(.success([calendar("me", "Me", primary: true), calendar("new", "New Team")]))
        await model.load()
        #expect(model.calendars.map(\.id) == ["me", "new"])
        #expect(source.calendarsCalls == 2)
    }

    @Test func aFailedRefreshKeepsTheList() async {
        let model = CalendarChoiceModel(source: source, settings: storage.makeStore())
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        await model.load()
        source.setCalendars(.failure(.offline))
        await model.load()
        #expect(model.loadState == .loaded)
        #expect(model.calendars.count == 1)
    }

    @Test func loadFailuresAreShown() async {
        source.setCalendars(.failure(.offline))
        let model = CalendarChoiceModel(source: source, settings: storage.makeStore())
        await model.load()
        guard case .failed = model.loadState else {
            Issue.record("expected failure")
            return
        }
    }
}

@Suite("Network return")
struct NetworkReturnTests {
    @Test func onlyATransitionFromOfflineCounts() {
        #expect(SystemEventMonitor.becameAvailable(previously: false, now: true))
        #expect(!SystemEventMonitor.becameAvailable(previously: nil, now: true))
        #expect(!SystemEventMonitor.becameAvailable(previously: true, now: true))
        #expect(!SystemEventMonitor.becameAvailable(previously: true, now: false))
    }
}

@Suite("Account data ownership")
struct AccountDataOwnershipTests {
    typealias Ownership = AccountDataOwnership

    func decide(_ stored: String?, _ email: String?, _ moment: Ownership.Moment) -> Ownership.Decision {
        Ownership.decide(storedOwner: stored, email: email, moment: moment)
    }

    @Test func knownEmailsMatchOnlyThemselves() {
        #expect(decide("a@x.com", "a@x.com", .newSignIn) == .keep(.known("a@x.com")))
        #expect(decide("a@x.com", "b@x.com", .newSignIn) == .startOver(.known("b@x.com")))
        #expect(decide(nil, "a@x.com", .newSignIn) == .startOver(.known("a@x.com")))
        #expect(decide("unverified:S1", "a@x.com", .newSignIn) == .startOver(.known("a@x.com")))
    }

    @Test func anUnknownEmailNeverMatchesOnSignIn() {
        #expect(decide("unverified:S1", nil, .newSignIn) == .startOver(.newProvisional))
        #expect(decide("a@x.com", nil, .newSignIn) == .startOver(.newProvisional))
        #expect(decide("", nil, .newSignIn) == .startOver(.newProvisional))
    }

    @Test func aStoredSessionAtLaunchKeepsItsOwnData() {
        #expect(decide("a@x.com", "a@x.com", .launchWithStoredSession) == .keep(.known("a@x.com")))
        #expect(decide(nil, "a@x.com", .launchWithStoredSession) == .keep(.known("a@x.com")))
        #expect(decide("unverified:S1", nil, .launchWithStoredSession)
                == .checkSession(provisionalSessionID: "S1", ifSame: .known("unverified:S1"), ifDifferent: .newProvisional))
        #expect(decide(nil, nil, .launchWithStoredSession) == .keep(.newProvisional))
        #expect(decide("b@x.com", "a@x.com", .launchWithStoredSession) == .startOver(.known("a@x.com")))
        #expect(decide("a@x.com", nil, .launchWithStoredSession) == .startOver(.newProvisional))
        #expect(decide("", nil, .launchWithStoredSession) == .startOver(.newProvisional))
    }

    @Test func aLateEmailPromotesTheProvisionalOwnerOfTheSameSession() {
        let promote = Ownership.Decision.checkSession(provisionalSessionID: "S1", ifSame: .known("a@x.com"),
                                                       ifDifferent: .known("a@x.com"))
        #expect(decide("unverified:S1", "a@x.com", .emailLearned) == promote)
        #expect(decide("unverified:S1", "a@x.com", .launchWithStoredSession) == promote)
        #expect(decide("a@x.com", "a@x.com", .emailLearned) == .keep(.known("a@x.com")))
        #expect(decide("b@x.com", "a@x.com", .emailLearned) == .startOver(.known("a@x.com")))
    }

    @Test func provisionalOwnersNameTheirSession() {
        #expect(Ownership.provisionalOwner(sessionID: "S1") == "unverified:S1")
        #expect(Ownership.provisionalSessionID(of: "unverified:S1") == "S1")
        #expect(Ownership.provisionalSessionID(of: "a@x.com") == nil)
        #expect(Ownership.provisionalSessionID(of: nil) == nil)
    }
}
