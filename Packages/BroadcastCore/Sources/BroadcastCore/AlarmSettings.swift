import Foundation

public struct AlarmSettings: Codable, Sendable, Equatable, Hashable {
    public var alarmsEnabled: Bool
    public var mutedThrough: Date?
    // Google Calendar gives each instance of a recurring event its own event id, so one id is one occurrence.
    public var snoozedMeetingIDs: Set<Meeting.ID>

    public init(alarmsEnabled: Bool = true, mutedThrough: Date? = nil, snoozedMeetingIDs: Set<Meeting.ID> = []) {
        self.alarmsEnabled = alarmsEnabled
        self.mutedThrough = mutedThrough
        self.snoozedMeetingIDs = snoozedMeetingIDs
    }

    public func isMuted(at now: Date) -> Bool {
        guard let mutedThrough else { return false }
        return now < mutedThrough
    }

    public func isSnoozed(_ meetingID: Meeting.ID) -> Bool {
        snoozedMeetingIDs.contains(meetingID)
    }

    public func allowsAlarm(for meeting: Meeting, at now: Date) -> Bool {
        alarmsEnabled && !isMuted(at: now) && !isSnoozed(meeting.id)
    }

    public mutating func muteRestOfDay(now: Date, calendar: Calendar = .current) {
        mutedThrough = Self.endOfDay(containing: now, calendar: calendar)
    }

    public mutating func unmute() {
        mutedThrough = nil
    }

    public mutating func toggleSnooze(_ meetingID: Meeting.ID) {
        if snoozedMeetingIDs.remove(meetingID) == nil { snoozedMeetingIDs.insert(meetingID) }
    }

    public mutating func setSnoozed(_ snoozed: Bool, meetingID: Meeting.ID) {
        if snoozed { snoozedMeetingIDs.insert(meetingID) } else { snoozedMeetingIDs.remove(meetingID) }
    }

    public mutating func prune(meetings: [Meeting], now: Date) {
        let ended = Set(meetings.lazy.filter { $0.end <= now }.map(\.id))
        snoozedMeetingIDs.subtract(ended)
        if let mutedThrough, mutedThrough <= now { self.mutedThrough = nil }
    }

    public static func endOfDay(containing date: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
    }
}
