import BroadcastCore
import Foundation
import GoogleCalendarKit
import Testing
@testable import Broadcast

@Suite("Google event to meeting mapping")
struct MeetingMappingTests {
    @Test func mapsEveryField() {
        let start = TestDates.date(9, 30)
        let event = makeEvent(
            "evt_20261130T093000Z", calendarID: "team@group.calendar.google.com", title: "Standup", start: start,
            status: .declined, conferenceURL: URL(string: "https://meet.google.com/abc-defg-hij"),
            location: "Room 1", description: "Agenda: https://zoom.us/j/123")
        let meeting = MeetingMapping.meeting(from: event)
        #expect(meeting.id == event.id)
        #expect(meeting.id.contains("/"))
        #expect(meeting.title == "Standup")
        #expect(meeting.start == start)
        #expect(meeting.end == event.end)
        #expect(meeting.isDeclinedBySelf)
        #expect(!meeting.isAllDay)
        #expect(meeting.conferenceURL == event.conferenceURL)
        #expect(meeting.location == "Room 1")
        #expect(meeting.notes == "Agenda: https://zoom.us/j/123")
    }

    @Test(arguments: [ResponseStatus.accepted, .tentative, .needsAction, .none])
    func onlyDeclinedCountsAsDeclined(status: ResponseStatus) {
        let event = makeEvent("a", start: TestDates.date(9, 0), status: status)
        #expect(!MeetingMapping.meeting(from: event).isDeclinedBySelf)
    }

    @Test func recurringOccurrencesKeepTheirOwnIDs() {
        let monday = makeEvent("standup_20261130T090000Z", iCalUID: "standup@google.com", recurringEventID: "standup",
                               start: TestDates.date(9, 0))
        let tuesday = makeEvent("standup_20261201T090000Z", iCalUID: "standup@google.com", recurringEventID: "standup",
                                start: TestDates.date(9, 0, day: 31))
        #expect(MeetingMapping.occurrenceID(of: monday) != MeetingMapping.occurrenceID(of: tuesday))
    }

    @Test func aMovedOccurrenceKeepsItsID() {
        let planned = makeEvent("standup_20261130T090000Z", iCalUID: "standup@google.com", recurringEventID: "standup",
                                start: TestDates.date(9, 0))
        var moved = planned
        moved.start = TestDates.date(9, 30)
        #expect(MeetingMapping.occurrenceID(of: planned) == MeetingMapping.occurrenceID(of: moved))
    }

    @Test func theSameInviteInTwoCalendarsAlarmsOnce() {
        let start = TestDates.date(10, 0)
        let mine = makeEvent("x1", calendarID: "me@example.com", iCalUID: "uid-1", start: start)
        let shared = makeEvent("x2", calendarID: "team@example.com", iCalUID: "uid-1", start: start)
        let other = makeEvent("y", calendarID: "team@example.com", iCalUID: "uid-2", start: start)
        let meetings = MeetingMapping.meetings(from: [shared, other, mine], primaryCalendarID: "me@example.com")
        #expect(meetings.count == 2)
    }

    @Test func theOccurrenceIDDoesNotDependOnWhichCopiesAreWatched() {
        let start = TestDates.date(10, 0)
        let mine = makeEvent("x", calendarID: "me@example.com", iCalUID: "uid-1", start: start)
        let shared = makeEvent("x", calendarID: "aaa-team@example.com", iCalUID: "uid-1", start: start)
        let both = MeetingMapping.meetings(from: [mine, shared], primaryCalendarID: "me@example.com")
        let onlyShared = MeetingMapping.meetings(from: [shared], primaryCalendarID: "me@example.com")
        let onlyMine = MeetingMapping.meetings(from: [mine], primaryCalendarID: "me@example.com")
        #expect(both.map(\.id) == onlyShared.map(\.id))
        #expect(both.map(\.id) == onlyMine.map(\.id))
    }

    @Test func myOwnCopyDecidesWhetherIDeclined() {
        let start = TestDates.date(10, 0)
        let mine = makeEvent("x", calendarID: "me@example.com", iCalUID: "uid-1", start: start, status: .declined)
        let colleague = makeEvent("x", calendarID: "aaa-colleague@example.com", iCalUID: "uid-1", start: start,
                                  status: .accepted)
        let meetings = MeetingMapping.meetings(from: [colleague, mine], primaryCalendarID: "me@example.com")
        #expect(meetings.first?.isDeclinedBySelf == true)
        #expect(meetings.first?.isQualifying == false)
    }

    @Test func aLinkFromAnyCopyIsKept() {
        let start = TestDates.date(10, 0)
        let noLink = makeEvent("x", calendarID: "aaa@example.com", iCalUID: "uid-1", start: start, conferenceURL: nil)
        let linked = makeEvent("x", calendarID: "zzz@example.com", iCalUID: "uid-1", start: start,
                               conferenceURL: nil, location: "https://zoom.us/j/123456789")
        let meeting = MeetingMapping.meetings(from: [noLink, linked], primaryCalendarID: nil).first
        #expect(meeting?.meetingLink?.host() == "zoom.us")
        #expect(meeting?.isQualifying == true)
    }
}

@Suite("Sync window")
struct SyncWindowTests {
    @Test func coversTheWholeLocalDayPlusTheStartOfTomorrow() {
        let window = SyncWindow(now: TestDates.date(14, 0), calendar: TestDates.calendar)
        #expect(window.start == TestDates.date(0, 0))
        #expect(window.end == TestDates.date(0, 0, day: 31).addingTimeInterval(SyncWindow.tomorrowLookahead))
    }

    @Test func anAlarmWindowCrossingMidnightIsFetchedBeforeMidnight() {
        let lateEvening = TestDates.date(23, 50)
        let window = SyncWindow(now: lateEvening, calendar: TestDates.calendar)
        let finalBeatOffset = 90.09
        let justAfterMidnight = TestDates.date(0, 1, day: 31)
        #expect(justAfterMidnight < window.end)
        #expect(justAfterMidnight.addingTimeInterval(-finalBeatOffset) < TestDates.date(0, 0, day: 31))
        #expect(SyncWindow.tomorrowLookahead > finalBeatOffset + CalendarSync.refreshInterval)
    }

    @Test func followsTheTimeZone() {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let now = TestDates.date(14, 0)
        #expect(SyncWindow(now: now, calendar: tokyo).start == tokyo.startOfDay(for: now))
        #expect(SyncWindow(now: now, calendar: tokyo).start != SyncWindow(now: now, calendar: TestDates.calendar).start)
    }
}

@Suite("Calendar selection")
struct CalendarSelectionTests {
    @Test func defaultsToPrimaryAndVisibleSelectedCalendars() {
        let calendars = [
            calendar("me", "Me", primary: true, selected: false),
            calendar("team", "Team"),
            calendar("hidden", "Hidden", hidden: true),
            calendar("unticked", "Holidays", selected: false),
        ]
        #expect(CalendarSelection.defaultIDs(in: calendars) == ["me", "team"])
    }

    @Test func listsPrimaryFirstAndHidesHiddenUnlessWatched() {
        let calendars = [calendar("b", "beta"), calendar("h", "Hidden", hidden: true), calendar("me", "Zed", primary: true),
                         calendar("a", "Alpha")]
        #expect(CalendarSelection.listed(calendars, keeping: []).map(\.id) == ["me", "a", "b"])
        #expect(CalendarSelection.listed(calendars, keeping: ["h"]).map(\.id) == ["me", "a", "b", "h"])
    }
}

@MainActor
@Suite("Calendar sync")
struct CalendarSyncTests {
    let storage = TestDefaults()
    let source = FakeCalendarSource()
    let clock = TestClock(TestDates.date(9, 0))
    let settings: SettingsStore
    let sync: CalendarSync

    init() {
        settings = storage.makeStore()
        let clock = clock
        sync = CalendarSync(source: source, settings: settings, now: { clock.now }, calendar: { TestDates.calendar },
                            monotonicNow: { clock.uptime })
        sync.isActive = true
    }

    func refresh(_ reason: CalendarSync.Reason = .launch) async {
        await sync.requestRefresh(reason)?.value
    }

    @Test func fetchesTodayForTheChosenCalendarsAndMapsMeetings() async {
        settings.watchedCalendarIDs = ["me@example.com", "team"]
        source.enqueueEvents(.success([makeEvent("a", start: TestDates.date(9, 30))]))
        var published: [[Meeting]] = []
        sync.onMeetingsChange = { published.append($0) }

        await refresh()

        #expect(source.eventsRequests == [.init(
            calendarIDs: ["me@example.com", "team"], start: TestDates.date(0, 0),
            end: SyncWindow(now: clock.now, calendar: TestDates.calendar).end)])
        #expect(sync.meetings.map(\.title) == ["Standup"])
        #expect(sync.lastSynced == clock.now)
        #expect(sync.problem == nil)
        #expect(published.count == 1)
        #expect(settings.cachedMeetings == sync.meetings)
    }

    @Test func usesTheDefaultCalendarsUntilTheUserChooses() async {
        source.setCalendars(.success([calendar("me", "Me", primary: true), calendar("hidden", "H", hidden: true)]))
        await refresh()
        #expect(source.eventsRequests.first?.calendarIDs == ["me"])
        #expect(settings.watchedCalendarIDs == nil)
    }

    @Test func keepsTheLastGoodListWhenOffline() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.success([makeEvent("a", start: TestDates.date(9, 30))]), .failure(.offline))
        await refresh()
        let good = sync.meetings
        clock.advance(600)
        var problems: [SyncProblem?] = []
        sync.onProblemChange = { problems.append($0) }

        await refresh(.wake)

        #expect(sync.meetings == good)
        #expect(sync.problem == .offline)
        #expect(sync.lastSynced == TestDates.date(9, 0))
        #expect(problems == [.offline])
    }

    @Test func theNextSuccessClearsTheProblem() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.failure(.offline), .success([]))
        await refresh()
        #expect(sync.problem == .offline)
        await refresh(.networkAvailable)
        #expect(sync.problem == nil)
    }

    @Test func expiredSessionsAskForSignIn() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.failure(.reauthenticationRequired))
        await refresh()
        #expect(sync.problem == .signInRequired)
    }

    @Test func otherErrorsAreShownAsFailures() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.failure(.http(status: 500, message: nil)))
        await refresh()
        guard case .failed(let message) = sync.problem else {
            Issue.record("expected a failure, got \(String(describing: sync.problem))")
            return
        }
        #expect(message.contains("500"))
    }

    @Test func aSessionChangeMidFetchIsRetriedOnce() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.failure(.sessionChanged), .success([makeEvent("a", start: TestDates.date(9, 30))]))
        await refresh()
        #expect(source.eventsRequests.count == 2)
        #expect(sync.meetings.count == 1)
        #expect(sync.problem == nil)
    }

    @Test func aDeletedCalendarIsDroppedFromTheChoice() async {
        settings.watchedCalendarIDs = ["me", "gone"]
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        source.enqueueEvents(.failure(.notFound(message: nil)), .success([]))
        await refresh()
        #expect(settings.watchedCalendarIDs == ["me"])
        #expect(source.eventsRequests.last?.calendarIDs == ["me"])
        #expect(sync.problem == nil)
    }

    @Test func whenEveryChosenCalendarIsGoneItFallsBackToTheDefault() async {
        settings.watchedCalendarIDs = ["gone"]
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        source.enqueueEvents(.failure(.notFound(message: nil)), .success([]))
        await refresh()
        #expect(settings.watchedCalendarIDs == nil)
        #expect(source.eventsRequests.last?.calendarIDs == ["me"])
    }

    @Test func doesNothingWhileSignedOut() async {
        sync.isActive = false
        #expect(sync.requestRefresh(.launch) == nil)
        #expect(source.eventsRequests.isEmpty)
    }

    @Test func signingOutMidFetchDiscardsTheResult() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.success([makeEvent("a", start: TestDates.date(9, 30))]))
        let task = sync.requestRefresh(.launch)
        sync.isActive = false
        await task?.value
        #expect(sync.meetings.isEmpty)
    }

    @Test func requestsBeforeARefreshStartsShareIt() async {
        settings.watchedCalendarIDs = ["me"]
        let first = sync.requestRefresh(.launch)
        let second = sync.requestRefresh(.calendarsChanged)
        #expect(first == second)
        await first?.value
        #expect(source.eventsRequests.count == 1)
    }

    @Test func requestsDuringARefreshRunOneMoreRefresh() async {
        settings.watchedCalendarIDs = ["me"]
        let sync = sync
        source.duringNextEventsFetch {
            await MainActor.run {
                sync.requestRefresh(.calendarsChanged)
                sync.requestRefresh(.dayChanged)
            }
        }
        await sync.requestRefresh(.launch)?.value
        #expect(source.eventsRequests.count == 2)
    }

    @Test func openingTheMenuRefreshesAtMostOncePerMinute() async {
        settings.watchedCalendarIDs = ["me"]
        await refresh(.launch)
        clock.advance(30)
        await refresh(.menuOpened)
        #expect(source.eventsRequests.count == 1)
        clock.advance(CalendarSync.menuOpenThrottle)
        await refresh(.menuOpened)
        #expect(source.eventsRequests.count == 2)
        await refresh(.timeZoneChanged)
        #expect(source.eventsRequests.count == 3)
    }

    @Test func refreshPolicy() {
        let now: TimeInterval = 5000
        let recent = now - 10
        #expect(CalendarSync.shouldRefresh(for: .menuOpened, lastAttempt: nil, now: now))
        #expect(!CalendarSync.shouldRefresh(for: .menuOpened, lastAttempt: recent, now: now))
        #expect(!CalendarSync.shouldRefresh(for: .interval, lastAttempt: recent, now: now))
        for reason in [CalendarSync.Reason.wake, .networkAvailable, .dayChanged, .timeZoneChanged, .calendarsChanged,
                       .signedIn, .launch, .clockChanged] {
            #expect(CalendarSync.shouldRefresh(for: reason, lastAttempt: recent, now: now))
        }
    }

    @Test func settingTheClockBackDoesNotStopPeriodicRefreshes() async {
        settings.watchedCalendarIDs = ["me"]
        await refresh(.launch)
        clock.setWallClock(clock.now.addingTimeInterval(-3 * 3600))
        clock.advance(CalendarSync.refreshInterval)
        await refresh(.interval)
        #expect(source.eventsRequests.count == 2)
    }

    @Test func changingTheChoiceMidFetchDiscardsTheOldResult() async {
        settings.watchedCalendarIDs = ["old"]
        source.enqueueEvents(.success([makeEvent("stale", title: "Old", start: TestDates.date(9, 30))]),
                             .success([makeEvent("fresh", title: "New", start: TestDates.date(9, 30))]))
        var published: [[String]] = []
        sync.onMeetingsChange = { published.append($0.map(\.title)) }
        let sync = sync
        let settings = settings
        source.duringNextEventsFetch {
            await MainActor.run {
                settings.watchedCalendarIDs = ["new"]
                sync.calendarSelectionChanged()
            }
        }
        await sync.requestRefresh(.launch)?.value
        #expect(published == [["New"]])
        #expect(source.eventsRequests.map(\.calendarIDs) == [["old"], ["new"]])
    }

    @Test func aStale404DoesNotOverwriteANewChoice() async {
        settings.watchedCalendarIDs = ["gone"]
        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        source.enqueueEvents(.failure(.notFound(message: nil)), .success([]))
        let sync = sync
        let settings = settings
        source.duringNextEventsFetch {
            await MainActor.run {
                settings.watchedCalendarIDs = ["me", "team"]
                sync.calendarSelectionChanged()
            }
        }
        await sync.requestRefresh(.launch)?.value
        #expect(settings.watchedCalendarIDs == ["me", "team"])
        #expect(source.eventsRequests.last?.calendarIDs == ["me", "team"])
        #expect(sync.problem == nil)
    }

    @Test func deselectingACalendarDropsItsMeetingsEvenOffline() async {
        settings.watchedCalendarIDs = ["me", "team"]
        source.enqueueEvents(.success([
            makeEvent("mine", calendarID: "me", title: "Mine", start: TestDates.date(9, 30)),
            makeEvent("theirs", calendarID: "team", title: "Theirs", start: TestDates.date(9, 45)),
            makeEvent("both", calendarID: "team", iCalUID: "both", title: "Both", start: TestDates.date(10, 0)),
            makeEvent("both", calendarID: "me", iCalUID: "both", title: "Both", start: TestDates.date(10, 0)),
        ]), .failure(.offline))
        await refresh()
        #expect(sync.meetings.map(\.title) == ["Mine", "Theirs", "Both"])

        settings.watchedCalendarIDs = ["me"]
        sync.calendarSelectionChanged()
        #expect(sync.meetings.map(\.title) == ["Mine", "Both"])
        await sync.finishPendingRefresh()
        #expect(sync.problem == .offline)
        #expect(sync.meetings.map(\.title) == ["Mine", "Both"])
        #expect(settings.cachedMeetings.map(\.title) == ["Mine", "Both"])
        #expect(storage.makeStore().cachedMeetingCopies.count == 2)
    }

    @Test func deselectingTheCalendarThatGaveTheLinkRebuildsTheMeetingOffline() async {
        settings.watchedCalendarIDs = ["me", "team"]
        sync.primaryCalendarID = { "me" }
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me", iCalUID: "u", title: "Sync", start: TestDates.date(10, 0),
                      conferenceURL: nil),
            makeEvent("x", calendarID: "team", iCalUID: "u", title: "Sync", start: TestDates.date(10, 0)),
        ]), .failure(.offline))
        await refresh()
        #expect(sync.meetings.first?.meetingLink != nil)

        settings.watchedCalendarIDs = ["me"]
        sync.calendarSelectionChanged()
        #expect(sync.meetings.map(\.title) == ["Sync"])
        #expect(sync.meetings.first?.meetingLink == nil)
        let restarted = CalendarSync(source: source, settings: storage.makeStore())
        #expect(restarted.meetings.first?.meetingLink == nil)
        #expect(storage.makeStore().cachedMeetingCopies.values.flatMap { $0 }.map(\.calendarID) == ["me"])
    }

    @Test func deselectingThePrimaryCopyLetsTheRemainingCopyDecide() async {
        settings.watchedCalendarIDs = ["me", "team"]
        sync.primaryCalendarID = { "me" }
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me", iCalUID: "u", start: TestDates.date(10, 0), status: .declined),
            makeEvent("x", calendarID: "team", iCalUID: "u", start: TestDates.date(10, 0)),
        ]), .failure(.offline))
        await refresh()
        #expect(sync.meetings.first?.isDeclinedBySelf == true)
        settings.watchedCalendarIDs = ["team"]
        sync.calendarSelectionChanged()
        #expect(sync.meetings.first?.isDeclinedBySelf == false)
    }

    @Test func withoutAKnownEmailThePrimaryCalendarFromTheListDecides() async {
        settings.watchedCalendarIDs = ["me", "team"]
        source.setCalendars(.success([calendar("team", "Team"), calendar("me", "Me", primary: true)]))
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me", iCalUID: "u", start: TestDates.date(9, 30), status: .declined),
            makeEvent("x", calendarID: "aaa", iCalUID: "u", start: TestDates.date(9, 30)),
        ]))
        await refresh()
        #expect(sync.meetings.count == 1)
        #expect(sync.meetings.first?.isDeclinedBySelf == true)
    }

    @Test func aKnownPrimaryCalendarNeedsNoCalendarList() async {
        settings.watchedCalendarIDs = ["me", "team"]
        sync.primaryCalendarID = { "me" }
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me", iCalUID: "u", start: TestDates.date(9, 30)),
            makeEvent("x", calendarID: "team", iCalUID: "u", start: TestDates.date(9, 30)),
        ]))
        await refresh()
        #expect(source.calendarsCalls == 0)
    }

    @Test func eventsWithoutAnICalUIDStayApartAcrossCalendars() async {
        settings.watchedCalendarIDs = ["me", "team"]
        source.enqueueEvents(.success([
            makeEvent("same", calendarID: "me", title: "Mine", start: TestDates.date(9, 30)),
            makeEvent("same", calendarID: "team", title: "Theirs", start: TestDates.date(9, 30)),
        ]))
        await refresh()
        #expect(Set(sync.meetings.map(\.title)) == ["Mine", "Theirs"])
    }

    @Test func aSuspendedSyncIgnoresRequestsAndDiscardsTheFetchInFlight() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.success([makeEvent("a", calendarID: "me", title: "Old", start: TestDates.date(9, 30))]))
        let sync = sync
        source.duringNextEventsFetch { await MainActor.run { sync.isSuspended = true } }
        await sync.requestRefresh(.launch)?.value
        #expect(sync.meetings.isEmpty)
        #expect(sync.requestRefresh(.wake) == nil)
        #expect(source.eventsRequests.count == 1)
        sync.isSuspended = false
        await sync.requestRefresh(.signedIn)?.value
        #expect(sync.meetings.map(\.title) == ["Old"])
    }

    @Test func aRerunQueuedBehindAFetchDoesNotRunWhileSuspended() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.success([makeEvent("a", calendarID: "me", title: "Old", start: TestDates.date(9, 30))]),
                             .success([makeEvent("b", calendarID: "me", title: "Other", start: TestDates.date(9, 30))]))
        var published: [[String]] = []
        sync.onMeetingsChange = { published.append($0.map(\.title)) }
        let sync = sync
        source.duringNextEventsFetch {
            await MainActor.run {
                sync.requestRefresh(.wake)
                sync.isSuspended = true
            }
        }
        await sync.requestRefresh(.launch)?.value
        #expect(source.eventsRequests.count == 1)
        #expect(published.isEmpty)
        #expect(settings.cachedMeetings.isEmpty)
    }

    @Test func aRerunQueuedBehindAFetchDoesNotRunWhileInactive() async {
        settings.watchedCalendarIDs = ["me"]
        let sync = sync
        source.duringNextEventsFetch {
            await MainActor.run {
                sync.requestRefresh(.wake)
                sync.isActive = false
            }
        }
        await sync.requestRefresh(.launch)?.value
        #expect(source.eventsRequests.count == 1)
        #expect(sync.meetings.isEmpty)
    }

    @Test func aCalendarConfirmedGoneLosesItsCachedMeetingsBeforeTheRetry() async {
        settings.watchedCalendarIDs = ["me", "gone"]
        source.setCalendars(.success([calendar("me", "Me", primary: true), calendar("gone", "Gone")]))
        source.enqueueEvents(.success([
            makeEvent("mine", calendarID: "me", title: "Mine", start: TestDates.date(9, 30)),
            makeEvent("theirs", calendarID: "gone", title: "Theirs", start: TestDates.date(9, 45)),
        ]), .failure(.notFound(message: nil)), .failure(.offline))
        await refresh()
        #expect(sync.meetings.map(\.title) == ["Mine", "Theirs"])

        source.setCalendars(.success([calendar("me", "Me", primary: true)]))
        await refresh(.wake)
        #expect(settings.watchedCalendarIDs == ["me"])
        #expect(sync.problem == .offline)
        #expect(sync.meetings.map(\.title) == ["Mine"])
        #expect(storage.makeStore().cachedMeetings.map(\.title) == ["Mine"])
    }

    @Test func theDefaultChoiceListAlsoNamesThePrimaryCalendar() async {
        source.setCalendars(.success([calendar("team", "Team"), calendar("me", "Me", primary: true)]))
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me", iCalUID: "u", start: TestDates.date(9, 30), status: .declined),
            makeEvent("x", calendarID: "team", iCalUID: "u", start: TestDates.date(9, 30)),
        ]))
        await refresh()
        #expect(source.calendarsCalls == 1)
        #expect(sync.meetings.first?.isDeclinedBySelf == true)
    }

    @Test func onlyARequestThatReachedGoogleConfirmsTheSession() async {
        var outcomes: [SyncProblem?] = []
        sync.onSessionOutcome = { outcomes.append($0) }
        settings.watchedCalendarIDs = []
        await refresh()
        #expect(outcomes.isEmpty)
        settings.watchedCalendarIDs = ["me"]
        await refresh(.wake)
        #expect(outcomes == [nil])
        settings.watchedCalendarIDs = nil
        await refresh(.wake)
        #expect(outcomes == [nil, nil])
    }

    @Test func aRestoredSnapshotBringsBackMeetingsAndTheirCopies() async {
        settings.watchedCalendarIDs = ["me", "team"]
        source.enqueueEvents(.success([
            makeEvent("a", calendarID: "me", title: "Mine", start: TestDates.date(9, 30)),
            makeEvent("b", calendarID: "team", title: "Theirs", start: TestDates.date(9, 45)),
        ]))
        await refresh()
        let snapshot = sync.snapshot
        sync.clear()
        sync.restore(snapshot)
        #expect(sync.meetings.map(\.title) == ["Mine", "Theirs"])
        #expect(sync.lastSynced == snapshot.lastSynced)
        #expect(settings.cachedMeetingCopies.count == 2)
    }

    @Test func cachedMeetingsWithoutCalendarsAreDroppedOnAChoiceChange() {
        settings.cachedMeetings = [makeMeeting("old", start: TestDates.date(9, 30))]
        let restarted = CalendarSync(source: source, settings: settings)
        settings.watchedCalendarIDs = ["me"]
        restarted.calendarSelectionChanged()
        #expect(restarted.meetings.isEmpty)
    }

    @Test func meetingsUseTheAccountsOwnCopy() async {
        settings.watchedCalendarIDs = ["me@example.com", "team"]
        sync.primaryCalendarID = { "me@example.com" }
        source.enqueueEvents(.success([
            makeEvent("x", calendarID: "me@example.com", iCalUID: "u", start: TestDates.date(9, 30), status: .declined),
            makeEvent("x", calendarID: "aaa", iCalUID: "u", start: TestDates.date(9, 30)),
        ]))
        await refresh()
        #expect(sync.meetings.count == 1)
        #expect(sync.meetings.first?.isDeclinedBySelf == true)
    }

    @Test func clearForgetsMeetingsAndTheCache() async {
        settings.watchedCalendarIDs = ["me"]
        source.enqueueEvents(.success([makeEvent("a", start: TestDates.date(9, 30))]))
        await refresh()
        sync.clear()
        #expect(sync.meetings.isEmpty)
        #expect(settings.cachedMeetings.isEmpty)
        #expect(sync.lastSynced == nil)
    }

    @Test func startsFromTheCachedMeetings() {
        let cached = [makeMeeting("a", start: TestDates.date(9, 30))]
        settings.cachedMeetings = cached
        let restarted = CalendarSync(source: source, settings: storage.makeStore())
        #expect(restarted.meetings == cached)
    }

    @Test func problemsMapToErrors() {
        #expect(SyncProblem(GoogleCalendarError.offline) == .offline)
        #expect(SyncProblem(GoogleCalendarError.notSignedIn) == .signInRequired)
        #expect(SyncProblem(GoogleCalendarError.unauthorized) == .signInRequired)
        #expect(SyncProblem(GoogleCalendarError.rateLimited(retryAfter: 3)) != .offline)
        #expect(!GoogleErrorText.shouldShow(CancellationError()))
        #expect(!GoogleErrorText.shouldShow(GoogleCalendarError.signInCancelled))
        #expect(GoogleErrorText.shouldShow(GoogleCalendarError.offline))
    }
}
