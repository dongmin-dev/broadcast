import Foundation

public struct GoogleCalendar: Sendable, Hashable, Identifiable {
    public var id: String
    public var name: String
    public var colorHex: String?
    public var isPrimary: Bool
    public var isSelected: Bool
    public var isHidden: Bool

    public init(id: String, name: String, colorHex: String?, isPrimary: Bool, isSelected: Bool, isHidden: Bool = false) {
        self.id = id
        self.name = name
        self.colorHex = colorHex
        self.isPrimary = isPrimary
        self.isSelected = isSelected
        self.isHidden = isHidden
    }
}

public enum ResponseStatus: String, Sendable, Hashable, Codable {
    case accepted, declined, tentative, needsAction
    case none
}

public struct GoogleCalendarEvent: Sendable, Hashable, Identifiable {
    public var id: String
    // Google instance IDs are <recurringEventId>_<original start> and survive moving an occurrence.
    public var eventID: String
    public var calendarID: String
    public var recurringEventID: String?
    public var iCalUID: String?
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    public var isCancelled: Bool
    public var selfResponseStatus: ResponseStatus
    public var conferenceURL: URL?
    public var location: String?
    public var description: String?
    public var htmlLink: URL?

    public init(
        eventID: String, calendarID: String, recurringEventID: String? = nil, iCalUID: String? = nil,
        title: String, start: Date, end: Date,
        isAllDay: Bool, isCancelled: Bool, selfResponseStatus: ResponseStatus,
        conferenceURL: URL?, location: String?, description: String?, htmlLink: URL?
    ) {
        self.id = Self.makeID(calendarID: calendarID, eventID: eventID)
        self.eventID = eventID
        self.calendarID = calendarID
        self.recurringEventID = recurringEventID
        self.iCalUID = iCalUID
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.isCancelled = isCancelled
        self.selfResponseStatus = selfResponseStatus
        self.conferenceURL = conferenceURL
        self.location = location
        self.description = description
        self.htmlLink = htmlLink
    }

    public static func makeID(calendarID: String, eventID: String) -> String {
        FormEncoding.escape(calendarID) + "/" + FormEncoding.escape(eventID)
    }
}

struct CalendarListPage: Decodable {
    struct Entry: Decodable {
        let id: String
        let summary: String?
        let summaryOverride: String?
        let backgroundColor: String?
        let primary: Bool?
        let selected: Bool?
        let hidden: Bool?
        let deleted: Bool?
    }

    let items: [Entry]?
    let nextPageToken: String?
}

extension GoogleCalendar {
    init(_ entry: CalendarListPage.Entry) {
        self.init(
            id: entry.id,
            name: entry.summaryOverride ?? entry.summary ?? entry.id,
            colorHex: entry.backgroundColor,
            isPrimary: entry.primary ?? false,
            isSelected: entry.selected ?? false,
            isHidden: entry.hidden ?? false
        )
    }
}

struct EventsPage: Decodable {
    let items: [EventResource]?
    let nextPageToken: String?
    let timeZone: String?
}

struct EventResource: Decodable {
    struct EventDateTime: Decodable {
        let date: String?
        let dateTime: String?
        let timeZone: String?
    }

    struct Attendee: Decodable {
        let isSelf: Bool?
        let responseStatus: String?

        enum CodingKeys: String, CodingKey {
            case isSelf = "self"
            case responseStatus
        }
    }

    struct ConferenceData: Decodable {
        struct EntryPoint: Decodable {
            let entryPointType: String?
            let uri: String?
        }

        let entryPoints: [EntryPoint]?
    }

    let id: String
    let recurringEventId: String?
    let iCalUID: String?
    let status: String?
    let summary: String?
    let description: String?
    let location: String?
    let htmlLink: String?
    let hangoutLink: String?
    let start: EventDateTime?
    let end: EventDateTime?
    let originalStartTime: EventDateTime?
    let attendees: [Attendee]?
    let conferenceData: ConferenceData?
}

enum EventMapping {
    static func event(
        from resource: EventResource,
        calendarID: String,
        allDayTimeZone: TimeZone,
        calendarTimeZone: TimeZone? = nil
    ) -> GoogleCalendarEvent? {
        let isCancelled = resource.status == "cancelled"
        let zones = Zones(allDay: allDayTimeZone, calendar: calendarTimeZone)
        let startValue = resource.start ?? (isCancelled ? resource.originalStartTime : nil)
        guard let startValue, let (start, isAllDay) = parse(startValue, zones: zones) else { return nil }
        let end = resource.start == nil ? nil : resource.end.flatMap { parse($0, zones: zones)?.0 }

        let selfStatus = resource.attendees?
            .first { $0.isSelf == true }?
            .responseStatus
            .flatMap(ResponseStatus.init(rawValue:)) ?? ResponseStatus.none

        let videoEntry = resource.conferenceData?.entryPoints?.first { $0.entryPointType == "video" }?.uri
        let conference = (resource.hangoutLink ?? videoEntry).flatMap { URL(string: $0) }

        return GoogleCalendarEvent(
            eventID: resource.id,
            calendarID: calendarID,
            recurringEventID: resource.recurringEventId,
            iCalUID: resource.iCalUID,
            title: resource.summary ?? "",
            start: start,
            end: end ?? (isAllDay ? RFC3339.endOfDay(containing: start, timeZone: allDayTimeZone) : start),
            isAllDay: isAllDay,
            isCancelled: isCancelled,
            selfResponseStatus: selfStatus,
            conferenceURL: conference,
            location: resource.location.flatMap { $0.isEmpty ? nil : $0 },
            description: resource.description.flatMap { $0.isEmpty ? nil : $0 },
            htmlLink: resource.htmlLink.flatMap { URL(string: $0) }
        )
    }

    struct Zones {
        let allDay: TimeZone
        let calendar: TimeZone?
    }

    static func parse(_ value: EventResource.EventDateTime, allDayTimeZone: TimeZone) -> (Date, Bool)? {
        parse(value, zones: Zones(allDay: allDayTimeZone, calendar: nil))
    }

    static func parse(_ value: EventResource.EventDateTime, zones: Zones) -> (Date, Bool)? {
        if let dateTime = value.dateTime {
            if let local = RFC3339.LocalDateTime(dateTime) {
                let zone = value.timeZone.flatMap(TimeZone.init(identifier:)) ?? zones.calendar ?? zones.allDay
                return local.date(in: zone).map { ($0, false) }
            }
            return RFC3339.date(from: dateTime).map { ($0, false) }
        }
        if let date = value.date {
            return RFC3339.allDayDate(from: date, timeZone: zones.allDay).map { ($0, true) }
        }
        return nil
    }
}

enum RFC3339 {
    static func date(from string: String) -> Date? {
        if let date = try? Date(string, strategy: .iso8601) { return date }
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        return try? withFraction.parse(string)
    }

    static func allDayDate(from string: String, timeZone: TimeZone) -> Date? {
        let parts = string.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    struct LocalDateTime {
        let components: DateComponents
        let fraction: Double

        init?(_ string: String) {
            let pattern = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(\.\d+)?$/
            guard let match = string.wholeMatch(of: pattern),
                  let year = Int(match.1), let month = Int(match.2), let day = Int(match.3),
                  let hour = Int(match.4), let minute = Int(match.5), let second = Int(match.6)
            else { return nil }
            components = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
            fraction = match.7.flatMap { Double("0" + $0) } ?? 0
        }

        func date(in timeZone: TimeZone) -> Date? {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            return calendar.date(from: components)?.addingTimeInterval(fraction)
        }
    }

    static func endOfDay(containing date: Date, timeZone: TimeZone) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateInterval(of: .day, for: date)?.end ?? date.addingTimeInterval(86_400)
    }

    static func string(from date: Date) -> String {
        date.formatted(.iso8601)
    }
}
