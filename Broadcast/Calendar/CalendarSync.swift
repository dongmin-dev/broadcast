import BroadcastCore
import Foundation
import GoogleCalendarKit
import Observation

@MainActor
@Observable
final class CalendarSync {
    nonisolated static let refreshInterval: TimeInterval = 5 * 60
    nonisolated static let menuOpenThrottle: TimeInterval = 60

    enum Reason: Equatable, Sendable {
        case launch
        case interval
        case wake
        case networkAvailable
        case dayChanged
        case timeZoneChanged
        case menuOpened
        case calendarsChanged
        case signedIn
        case clockChanged
    }

    struct Superseded: Error {}

    struct Snapshot: Equatable {
        var attributed: MeetingMapping.Attributed
        var lastSynced: Date?
    }

    nonisolated static let monotonicOrigin = ContinuousClock.now
    nonisolated static func monotonicSeconds() -> TimeInterval {
        let elapsed = monotonicOrigin.duration(to: .now)
        return Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
    }

    private(set) var meetings: [Meeting]
    private(set) var lastSynced: Date?
    private(set) var problem: SyncProblem?
    private(set) var isSyncing = false

    @ObservationIgnored private let source: (any CalendarSource)?
    @ObservationIgnored private let settings: SettingsStore
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let calendar: @MainActor () -> Calendar
    @ObservationIgnored private let monotonicNow: @MainActor () -> TimeInterval
    @ObservationIgnored private var lastAttempt: TimeInterval?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var rerunRequested = false
    @ObservationIgnored private var periodic: Task<Void, Never>?

    @ObservationIgnored var isActive = false {
        didSet {
            guard !isActive else { return }
            generation += 1
            setProblem(nil)
        }
    }
    @ObservationIgnored var isSuspended = false {
        didSet {
            if isSuspended { generation += 1 }
        }
    }
    @ObservationIgnored var onMeetingsChange: (@MainActor ([Meeting]) -> Void)?
    @ObservationIgnored var onProblemChange: (@MainActor (SyncProblem?) -> Void)?
    @ObservationIgnored var onSessionOutcome: (@MainActor (SyncProblem?) -> Void)?
    @ObservationIgnored var primaryCalendarID: @MainActor () -> String? = { nil }

    init(
        source: (any CalendarSource)?,
        settings: SettingsStore,
        now: @escaping @MainActor () -> Date = { Date.now },
        calendar: @escaping @MainActor () -> Calendar = { Calendar.autoupdatingCurrent },
        monotonicNow: @escaping @MainActor () -> TimeInterval = { CalendarSync.monotonicSeconds() }
    ) {
        self.source = source
        self.settings = settings
        self.now = now
        self.calendar = calendar
        self.monotonicNow = monotonicNow
        meetings = settings.cachedMeetings
    }

    isolated deinit {
        periodic?.cancel()
        running?.cancel()
    }

    nonisolated static func shouldRefresh(for reason: Reason, lastAttempt: TimeInterval?, now: TimeInterval) -> Bool {
        guard let lastAttempt else { return true }
        let elapsed = now - lastAttempt
        switch reason {
        case .menuOpened, .interval: return elapsed >= menuOpenThrottle
        default: return true
        }
    }

    @discardableResult
    func requestRefresh(_ reason: Reason) -> Task<Void, Never>? {
        guard canSync, let source else { return nil }
        guard Self.shouldRefresh(for: reason, lastAttempt: lastAttempt, now: monotonicNow()) else { return running }
        if let running {
            rerunRequested = true
            return running
        }
        let task = Task { [weak self] in
            guard let self else { return }
            repeat {
                self.rerunRequested = false
                guard self.canSync else { break }
                await self.sync(from: source)
            } while self.rerunRequested && !Task.isCancelled
            self.running = nil
        }
        running = task
        return task
    }

    private var canSync: Bool { isActive && !isSuspended }

    func finishPendingRefresh() async {
        await running?.value
    }

    func startPeriodicRefresh() {
        periodic?.cancel()
        periodic = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Self.refreshInterval))
                guard !Task.isCancelled else { return }
                self?.requestRefresh(.interval)
            }
        }
    }

    func calendarSelectionChanged() {
        generation += 1
        if let watched = settings.watchedCalendarIDs {
            replaceMeetings(currentAttributed.keeping(calendars: watched))
        }
        requestRefresh(.calendarsChanged)
    }

    private var currentAttributed: MeetingMapping.Attributed {
        MeetingMapping.Attributed(meetings: meetings, copies: settings.cachedMeetingCopies)
    }

    var snapshot: Snapshot {
        Snapshot(attributed: currentAttributed, lastSynced: lastSynced)
    }

    func restore(_ snapshot: Snapshot) {
        generation += 1
        lastSynced = snapshot.lastSynced
        replaceMeetings(snapshot.attributed)
    }

    func clear() {
        generation += 1
        lastSynced = nil
        lastAttempt = nil
        setProblem(nil)
        replaceMeetings(.empty)
    }

    func forgetProblem() {
        setProblem(nil)
    }

    private func sync(from source: any CalendarSource) async {
        let startedAt = now()
        lastAttempt = monotonicNow()
        let generation = self.generation
        isSyncing = true
        defer { isSyncing = false }
        let window = SyncWindow(now: startedAt, calendar: calendar())
        var fetch = Fetch(source: source)
        do {
            let events = try await fetchEvents(&fetch, in: window, generation: generation, retriesLeft: 1)
            let primary = await primaryCalendarID(&fetch, for: events)
            guard isCurrent(generation) else { return }
            lastSynced = startedAt
            setProblem(nil)
            replaceMeetings(MeetingMapping.attributed(from: events, primaryCalendarID: primary))
            if fetch.reachedGoogle { onSessionOutcome?(nil) }
        } catch {
            guard isCurrent(generation), GoogleErrorText.shouldShow(error) else { return }
            let problem = SyncProblem(error)
            setProblem(problem)
            onSessionOutcome?(problem)
        }
    }

    private func isCurrent(_ generation: Int) -> Bool {
        generation == self.generation && canSync
    }

    private struct Fetch {
        private let source: any CalendarSource
        private(set) var listed: [GoogleCalendar]?
        private(set) var reachedGoogle = false

        init(source: any CalendarSource) { self.source = source }

        mutating func calendars() async throws -> [GoogleCalendar] {
            let calendars = try await source.calendars()
            listed = calendars
            reachedGoogle = true
            return calendars
        }

        mutating func events(in ids: Set<String>, window: SyncWindow) async throws -> [GoogleCalendarEvent] {
            let events = try await source.events(in: ids, from: window.start, to: window.end)
            if !ids.isEmpty { reachedGoogle = true }
            return events
        }
    }

    private func primaryCalendarID(_ fetch: inout Fetch, for events: [GoogleCalendarEvent]) async -> String? {
        if let known = primaryCalendarID() { return known }
        guard Set(events.map(\.calendarID)).count > 1 else { return nil }
        let calendars: [GoogleCalendar]?
        if let listed = fetch.listed {
            calendars = listed
        } else {
            calendars = try? await fetch.calendars()
        }
        return calendars?.first(where: \.isPrimary)?.id
    }

    private func fetchEvents(_ fetch: inout Fetch, in window: SyncWindow, generation: Int,
                             retriesLeft: Int) async throws -> [GoogleCalendarEvent] {
        let chosen = settings.watchedCalendarIDs
        var ids = chosen ?? []
        if chosen == nil { ids = CalendarSelection.defaultIDs(in: try await fetch.calendars()) }
        do {
            return try await fetch.events(in: ids, window: window)
        } catch GoogleCalendarError.sessionChanged where retriesLeft > 0 {
            return try await fetchEvents(&fetch, in: window, generation: generation, retriesLeft: retriesLeft - 1)
        } catch GoogleCalendarError.notFound where retriesLeft > 0 && chosen != nil {
            let existing = Set(try await fetch.calendars().map(\.id))
            guard isCurrent(generation), settings.watchedCalendarIDs == chosen else { throw Superseded() }
            let stillExisting = ids.intersection(existing)
            settings.watchedCalendarIDs = stillExisting.isEmpty ? nil : stillExisting
            replaceMeetings(currentAttributed.removing(calendars: ids.subtracting(existing)))
            return try await fetchEvents(&fetch, in: window, generation: generation, retriesLeft: retriesLeft - 1)
        }
    }

    private func replaceMeetings(_ attributed: MeetingMapping.Attributed) {
        let new = attributed.meetings
        settings.cachedMeetings = new
        settings.cachedMeetingCopies = attributed.copies
        guard new != meetings else { return }
        meetings = new
        onMeetingsChange?(new)
    }

    private func setProblem(_ new: SyncProblem?) {
        guard new != problem else { return }
        problem = new
        onProblemChange?(new)
    }
}
