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

    struct Attributed: Equatable {
        var meetings: [Meeting]
        var calendarIDs: [Meeting.ID: Set<String>]

        func keeping(calendars watched: Set<String>) -> Attributed {
            let kept = meetings.filter { !(calendarIDs[$0.id] ?? []).isDisjoint(with: watched) }
            let ids = Set(kept.map(\.id))
            return Attributed(meetings: kept, calendarIDs: calendarIDs.filter { ids.contains($0.key) })
        }
    }

    static func meetings(from events: [GoogleCalendarEvent], primaryCalendarID: String?) -> [Meeting] {
        attributed(from: events, primaryCalendarID: primaryCalendarID).meetings
    }

    static func attributed(from events: [GoogleCalendarEvent], primaryCalendarID: String?) -> Attributed {
        var order: [Meeting.ID] = []
        var copies: [Meeting.ID: [GoogleCalendarEvent]] = [:]
        for event in events.sorted(by: { ($0.start, $0.calendarID, $0.id) < ($1.start, $1.calendarID, $1.id) }) {
            let id = occurrenceID(of: event)
            if copies[id] == nil { order.append(id) }
            copies[id, default: []].append(event)
        }
        let meetings = order.compactMap { id in
            copies[id].flatMap { merged($0, id: id, primaryCalendarID: primaryCalendarID) }
        }
        return Attributed(meetings: meetings, calendarIDs: copies.mapValues { Set($0.map(\.calendarID)) })
    }

    static func occurrenceID(of event: GoogleCalendarEvent) -> Meeting.ID {
        guard let uid = event.iCalUID else { return "event/" + escaped(event.eventID) }
        guard let series = event.recurringEventID else { return escaped(uid) + "/" }
        let instancePrefix = series + "_"
        let instance = event.eventID.hasPrefix(instancePrefix)
            ? String(event.eventID.dropFirst(instancePrefix.count))
            : String(Int(event.start.timeIntervalSince1970))
        return escaped(uid) + "/" + escaped(instance)
    }

    private static func merged(_ copies: [GoogleCalendarEvent], id: Meeting.ID, primaryCalendarID: String?) -> Meeting? {
        guard let first = copies.first else { return nil }
        let own = copies.first { $0.calendarID == primaryCalendarID } ?? first
        var meeting = meeting(from: own)
        meeting.id = id
        if meeting.meetingLink == nil,
           let link = copies.lazy.compactMap({ Self.meeting(from: $0).meetingLink }).first {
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
