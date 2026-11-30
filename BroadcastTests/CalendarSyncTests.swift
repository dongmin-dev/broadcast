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
        let monday = makeEvent("standup_20261130T090000Z", start: TestDates.date(9, 0))
        let tuesday = makeEvent("standup_20261201T090000Z", start: TestDates.date(9, 0, day: 31))
        #expect(MeetingMapping.meeting(from: monday).id != MeetingMapping.meeting(from: tuesday).id)
    }

    @Test func theSameInviteInTwoCalendarsAlarmsOnce() {
        let start = TestDates.date(10, 0)
        let mine = makeEvent("x1", calendarID: "me@example.com", iCalUID: "uid-1", start: start)
        let shared = makeEvent("x2", calendarID: "team@example.com", iCalUID: "uid-1", start: start)
        let other = makeEvent("y", calendarID: "team@example.com", iCalUID: "uid-2", start: start)
        let meetings = MeetingMapping.meetings(from: [shared, other, mine])
        #expect(meetings.count == 2)
        #expect(meetings.map(\.id).contains(mine.id))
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
        sync = CalendarSync(source: source, settings: settings, now: { clock.now }, calendar: { TestDates.calendar })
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
        let now = TestDates.date(9, 0)
        let recent = now.addingTimeInterval(-10)
        #expect(CalendarSync.shouldRefresh(for: .menuOpened, lastAttempt: nil, now: now))
        #expect(!CalendarSync.shouldRefresh(for: .menuOpened, lastAttempt: recent, now: now))
        #expect(!CalendarSync.shouldRefresh(for: .interval, lastAttempt: recent, now: now))
        for reason in [CalendarSync.Reason.wake, .networkAvailable, .dayChanged, .timeZoneChanged, .calendarsChanged,
                       .signedIn, .launch] {
            #expect(CalendarSync.shouldRefresh(for: reason, lastAttempt: recent, now: now))
        }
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
