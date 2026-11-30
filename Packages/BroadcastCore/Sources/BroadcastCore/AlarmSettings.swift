import Foundation

/// The owner's alarm switches, passed into `AlarmPlanner`. Persist it as JSON (Codable).
///
/// A meeting that is disabled, muted or snoozed produces nothing at all: no text, no sound,
/// no flash, and it never counts as "an alarm is playing" for the back-to-back rule.
public struct AlarmSettings: Codable, Sendable, Equatable, Hashable {
    /// Master switch.
    public var alarmsEnabled: Bool
    /// Every alarm is muted while `now < mutedThrough` (see `muteRestOfDay`). Once that
    /// instant has passed the value is inactive by itself; `prune` clears it.
    public var mutedThrough: Date?
    /// Snoozed occurrences. One occurrence = one `Meeting.id` (calendar providers give each
    /// instance of a recurring event its own id), so snoozing one day never affects another.
    public var snoozedMeetingIDs: Set<Meeting.ID>

    public init(alarmsEnabled: Bool = true, mutedThrough: Date? = nil, snoozedMeetingIDs: Set<Meeting.ID> = []) {
        self.alarmsEnabled = alarmsEnabled
        self.mutedThrough = mutedThrough
        self.snoozedMeetingIDs = snoozedMeetingIDs
    }

    /// Whether "mute for the rest of today" is in effect at `now`.
    public func isMuted(at now: Date) -> Bool {
        guard let mutedThrough else { return false }
        return now < mutedThrough
    }

    public func isSnoozed(_ meetingID: Meeting.ID) -> Bool {
        snoozedMeetingIDs.contains(meetingID)
    }

    /// Whether the alarm of `meeting` may do anything at `now`.
    public func allowsAlarm(for meeting: Meeting, at now: Date) -> Bool {
        alarmsEnabled && !isMuted(at: now) && !isSnoozed(meeting.id)
    }

    /// Mutes every alarm until the end of the local day containing `now` (the next midnight
    /// in `calendar`'s time zone, DST-safe).
    public mutating func muteRestOfDay(now: Date, calendar: Calendar = .current) {
        mutedThrough = Self.endOfDay(containing: now, calendar: calendar)
    }

    public mutating func unmute() {
        mutedThrough = nil
    }

    /// Snoozes the meeting if it is not snoozed, otherwise un-snoozes it.
    public mutating func toggleSnooze(_ meetingID: Meeting.ID) {
        if snoozedMeetingIDs.remove(meetingID) == nil { snoozedMeetingIDs.insert(meetingID) }
    }

    public mutating func setSnoozed(_ snoozed: Bool, meetingID: Meeting.ID) {
        if snoozed { snoozedMeetingIDs.insert(meetingID) } else { snoozedMeetingIDs.remove(meetingID) }
    }

    /// Removes snoozes of meetings in `meetings` that have ended (`end <= now`), and clears an
    /// expired `mutedThrough`. IDs that are not in `meetings` are kept, because a failed or
    /// partial calendar fetch must not wipe the owner's snoozes.
    public mutating func prune(meetings: [Meeting], now: Date) {
        let ended = Set(meetings.lazy.filter { $0.end <= now }.map(\.id))
        snoozedMeetingIDs.subtract(ended)
        if let mutedThrough, mutedThrough <= now { self.mutedThrough = nil }
    }

    /// The first instant of the local day after the one containing `date`.
    public static func endOfDay(containing date: Date, calendar: Calendar = .current) -> Date {
        let start = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: start) ?? start.addingTimeInterval(86_400)
    }
}
