import BroadcastCore
import Foundation
import GoogleCalendarKit

protocol CalendarSource: Sendable {
    func calendars() async throws -> [GoogleCalendar]
    func events(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [GoogleCalendarEvent]
}

extension GoogleCalendarClient: CalendarSource {
    func events(in calendarIDs: Set<String>, from start: Date, to end: Date) async throws -> [GoogleCalendarEvent] {
        try await events(calendarIDs: calendarIDs, from: start, to: end)
    }
}

enum MeetingMapping {
    static func meeting(from event: GoogleCalendarEvent) -> Meeting {
        Meeting(
            id: event.id,
            title: event.title,
            start: event.start,
            end: event.end,
            isAllDay: event.isAllDay,
            isCancelled: event.isCancelled,
            isDeclinedBySelf: event.selfResponseStatus == .declined,
            conferenceURL: event.conferenceURL,
            location: event.location,
            notes: event.description
        )
    }

    static func meetings(from events: [GoogleCalendarEvent]) -> [Meeting] {
        var seen = Set<SameEventKey>()
        return events
            .sorted { ($0.start, $0.calendarID, $0.id) < ($1.start, $1.calendarID, $1.id) }
            .filter { seen.insert(SameEventKey($0)).inserted }
            .map(meeting(from:))
    }

    private struct SameEventKey: Hashable {
        var identity: String
        var start: Date

        init(_ event: GoogleCalendarEvent) {
            identity = event.iCalUID ?? event.id
            start = event.start
        }
    }
}

struct SyncWindow: Equatable {
    static let tomorrowLookahead: TimeInterval = 3 * 3600

    var start: Date
    var end: Date

    init(now: Date, calendar: Calendar) {
        start = calendar.startOfDay(for: now)
        end = AlarmSettings.endOfDay(containing: now, calendar: calendar).addingTimeInterval(Self.tomorrowLookahead)
    }
}

enum CalendarSelection {
    static func defaultIDs(in calendars: [GoogleCalendar]) -> Set<String> {
        Set(calendars.filter { $0.isPrimary || ($0.isSelected && !$0.isHidden) }.map(\.id))
    }

    static func listed(_ calendars: [GoogleCalendar], keeping watched: Set<String>) -> [GoogleCalendar] {
        calendars
            .filter { !$0.isHidden || watched.contains($0.id) }
            .sorted { lhs, rhs in
                if lhs.isPrimary != rhs.isPrimary { return lhs.isPrimary }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }
}
