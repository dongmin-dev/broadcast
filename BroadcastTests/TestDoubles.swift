import AppKit
import BroadcastCore
import Foundation
import GoogleCalendarKit
import ServiceManagement
import Synchronization
@testable import Broadcast

@MainActor
final class TestDefaults {
    let suiteName = "BroadcastTests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: suiteName)!
    }

    isolated deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    func makeStore() -> SettingsStore { SettingsStore(defaults: defaults) }
}

@MainActor
final class TestClock {
    var now: Date
    private(set) var uptime: TimeInterval = 1000

    init(_ now: Date) { self.now = now }

    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
        uptime += seconds
    }

    func setWallClock(_ date: Date) { now = date }
}

enum TestDates {
    static let timeZone = TimeZone(identifier: "Europe/London")!

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    static func date(_ hour: Int, _ minute: Int, _ second: Double = 0, day: Int = 30) -> Date {
        let whole = calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
        return whole.addingTimeInterval(second)
    }
}

func makeEvent(
    _ eventID: String, calendarID: String = "me@example.com", iCalUID: String? = nil,
    recurringEventID: String? = nil, title: String = "Standup",
    start: Date, minutes: Double = 30, status: ResponseStatus = .accepted,
    conferenceURL: URL? = URL(string: "https://meet.google.com/abc-defg-hij"),
    location: String? = nil, description: String? = nil, isAllDay: Bool = false
) -> GoogleCalendarEvent {
    GoogleCalendarEvent(
        eventID: eventID, calendarID: calendarID, recurringEventID: recurringEventID, iCalUID: iCalUID,
        title: title, start: start,
        end: start.addingTimeInterval(minutes * 60), isAllDay: isAllDay, isCancelled: false,
        selfResponseStatus: status, conferenceURL: conferenceURL, location: location, description: description,
        htmlLink: nil)
}

func makeMeeting(_ id: String, _ title: String = "Standup", start: Date, minutes: Double = 30,
                 link: URL? = URL(string: "https://meet.google.com/abc-defg-hij")) -> Meeting {
    Meeting(id: id, title: title, start: start, end: start.addingTimeInterval(minutes * 60), conferenceURL: link)
}

final class FakeCalendarSource: CalendarSource {
    struct EventsRequest: Equatable {
        var calendarIDs: Set<String>
        var start: Date
        var end: Date
    }

    private struct State {
        var calendars: Result<[GoogleCalendar], GoogleCalendarError> = .success([])
        var eventResults: [Result<[GoogleCalendarEvent], GoogleCalendarError>] = []
        var lastEvents: Result<[GoogleCalendarEvent], GoogleCalendarError> = .success([])
        var eventsRequests: [EventsRequest] = []
        var calendarsCalls = 0
    }

    private let state = Mutex(State())
    private let nextEventsFetchHook = Mutex<(@Sendable () async -> Void)?>(nil)
    private let nextCalendarsFetchHook = Mutex<(@Sendable () async -> Void)?>(nil)

    func duringNextCalendarsFetch(_ body: @escaping @Sendable () async -> Void) {
        nextCalendarsFetchHook.withLock { $0 = body }
    }

    func duringNextEventsFetch(_ body: @escaping @Sendable () async -> Void) {
        nextEventsFetchHook.withLock { $0 = body }
    }

    func setCalendars(_ result: Result<[GoogleCalendar], GoogleCalendarError>) {
        state.withLock { $0.calendars = result }
    }

    func enqueueEvents(_ results: Result<[GoogleCalendarEvent], GoogleCalendarError>...) {
        state.withLock { $0.eventResults += results }
    }

    var eventsRequests: [EventsRequest] { state.withLock { $0.eventsRequests } }
    var calendarsCalls: Int { state.withLock { $0.calendarsCalls } }

    func calendars() async throws -> [GoogleCalendar] {
        let hook = nextCalendarsFetchHook.withLock { hook in
            defer { hook = nil }
            return hook
        }
        await hook?()
        return try state.withLock { state in
            state.calendarsCalls += 1
            return try state.calendars.get()
        }
    }

    func events(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [GoogleCalendarEvent] {
        let hook = nextEventsFetchHook.withLock { hook in
            defer { hook = nil }
            return hook
        }
        await hook?()
        return try state.withLock { state in
            state.eventsRequests.append(EventsRequest(calendarIDs: calendarIDs, start: start, end: end))
            if !state.eventResults.isEmpty { state.lastEvents = state.eventResults.removeFirst() }
            return try state.lastEvents.get()
        }
    }
}

@MainActor
final class FakeAccountSession: GoogleAccountSession {
    var isSignedIn = false
    var accountEmail: String? {
        didSet { accountID = accountEmail.map { "sub:" + $0 } }
    }
    var accountID: String?
    var isSigningIn = false
    var signInResult: Result<String?, GoogleCalendarError> = .success("me@example.com")
    var signOutError: GoogleCalendarError?
    var whileRevokingAtGoogle: (@MainActor () async -> Void)?
    var afterInstallingNewAccount: (@MainActor () async -> Void)?
    var signInCalls = 0
    var sessionID = "stored-session"
    var signInAccountID: String?

    func signIn() async throws {
        signInCalls += 1
        let email = try signInResult.get()
        isSignedIn = true
        accountEmail = email
        if let signInAccountID { accountID = signInAccountID }
        sessionID = UUID().uuidString
        await afterInstallingNewAccount?()
    }

    func signOut() async throws {
        if let signOutError { throw signOutError }
        isSignedIn = false
        accountEmail = nil
        await whileRevokingAtGoogle?()
    }

    func expireSession() {
        isSignedIn = false
        accountEmail = nil
    }

    var credentialIdentity: CredentialIdentity? {
        isSignedIn ? CredentialIdentity(sessionID: sessionID, accountID: accountID, email: accountEmail) : nil
    }
}

final class Gate: Sendable {
    private let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    func open() {
        continuation.yield()
        continuation.finish()
    }

    func wait() async {
        for await _ in stream { return }
    }
}

@MainActor
final class FakeAlarmTimer: AlarmTimer {
    private(set) var delay: TimeInterval?
    private var action: (@MainActor () -> Void)?

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        self.delay = delay
        self.action = action
    }

    func cancel() {
        delay = nil
        action = nil
    }

    func fire() {
        let action = self.action
        delay = nil
        self.action = nil
        action?()
    }
}

@MainActor
final class FakeLoginItemService: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    var statusAfterRegister: SMAppService.Status = .enabled
    var registerError: (any Error)?

    func register() throws {
        if let registerError { throw registerError }
        status = statusAfterRegister
    }

    func unregister() throws {
        status = .notRegistered
    }
}

func calendar(_ id: String, _ name: String, primary: Bool = false, selected: Bool = true,
              hidden: Bool = false) -> GoogleCalendar {
    GoogleCalendar(id: id, name: name, colorHex: "#4285f4", isPrimary: primary, isSelected: selected, isHidden: hidden)
}

@MainActor
final class FakeStatusItemSurface: StatusItemSurface {
    enum Event: Equatable {
        case length(CGFloat)
        case image(width: CGFloat)
    }

    private(set) var events: [Event] = []
    private(set) var lastAccessibilityLabel: String?
    private var storedLength: CGFloat = -1

    var length: CGFloat {
        get { storedLength }
        set {
            storedLength = newValue
            events.append(.length(newValue))
        }
    }

    func show(_ image: NSImage, accessibilityLabel: String, toolTip: String?) {
        events.append(.image(width: image.size.width))
        lastAccessibilityLabel = accessibilityLabel
    }

    func clear() { events = [] }
}
