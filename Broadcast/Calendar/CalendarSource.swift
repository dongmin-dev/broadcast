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

    struct CalendarCopy: Codable, Equatable {
        var calendarID: String
        var isPrimary: Bool
        var stored: StoredMeeting

        init(calendarID: String, isPrimary: Bool, meeting: Meeting) {
            self.calendarID = calendarID
            self.isPrimary = isPrimary
            stored = StoredMeeting(meeting)
        }

        var meeting: Meeting { stored.meeting }
    }

    struct Attributed: Equatable {
        var meetings: [Meeting]
        var copies: [Meeting.ID: [CalendarCopy]]

        static let empty = Attributed(meetings: [], copies: [:])

        func keeping(calendars watched: Set<String>) -> Attributed {
            var keptCopies: [Meeting.ID: [CalendarCopy]] = [:]
            let kept = meetings.compactMap { meeting -> Meeting? in
                let remaining = (copies[meeting.id] ?? []).filter { watched.contains($0.calendarID) }
                guard let merged = MeetingMapping.merged(remaining, id: meeting.id) else { return nil }
                keptCopies[meeting.id] = remaining
                return merged
            }
            return Attributed(meetings: kept, copies: keptCopies)
        }

        func removing(calendars gone: Set<String>) -> Attributed {
            let remaining = Set(copies.values.joined().map(\.calendarID)).subtracting(gone)
            return keeping(calendars: remaining)
        }
    }

    static func meetings(from events: [GoogleCalendarEvent], primaryCalendarID: String?) -> [Meeting] {
        attributed(from: events, primaryCalendarID: primaryCalendarID).meetings
    }

    static func attributed(from events: [GoogleCalendarEvent], primaryCalendarID: String?) -> Attributed {
        var order: [Meeting.ID] = []
        var copies: [Meeting.ID: [CalendarCopy]] = [:]
        for event in events.sorted(by: { ($0.start, $0.calendarID, $0.id) < ($1.start, $1.calendarID, $1.id) }) {
            let id = occurrenceID(of: event)
            if copies[id] == nil { order.append(id) }
            copies[id, default: []].append(
                CalendarCopy(calendarID: event.calendarID, isPrimary: event.calendarID == primaryCalendarID,
                             meeting: meeting(from: event)))
        }
        let meetings = order.compactMap { id in copies[id].flatMap { merged($0, id: id) } }
        return Attributed(meetings: meetings, copies: copies)
    }

    static func occurrenceID(of event: GoogleCalendarEvent) -> Meeting.ID {
        guard let uid = event.iCalUID else { return "event/" + escaped(event.id) }
        guard let series = event.recurringEventID else { return escaped(uid) + "/" }
        let instancePrefix = series + "_"
        let instance = event.eventID.hasPrefix(instancePrefix)
            ? String(event.eventID.dropFirst(instancePrefix.count))
            : String(Int(event.start.timeIntervalSince1970))
        return escaped(uid) + "/" + escaped(instance)
    }

    static func merged(_ copies: [CalendarCopy], id: Meeting.ID) -> Meeting? {
        guard let first = copies.first else { return nil }
        let own = copies.first(where: \.isPrimary) ?? first
        var meeting = own.meeting
        meeting.id = id
        if meeting.meetingLink == nil, let link = copies.lazy.compactMap(\.meeting.meetingLink).first {
            meeting.conferenceURL = link
        }
        return meeting
    }

    private static func escaped(_ part: String) -> String {
        part.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? part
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
