import Foundation

/// Everything the status menu shows. Built from stub data for now; the
/// calendar integration later produces the same value from real meetings.
struct StatusMenuModel: Equatable, Sendable {
    struct Meeting: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var start: Date
        /// The alarm for this meeting will not play.
        var isSnoozed: Bool = false
    }

    /// The rest of today's meetings that have an online-meeting link, sorted by start.
    var meetings: [Meeting] = []
    /// Master switch. Off: no alarms at all.
    var alarmsEnabled: Bool = true
    /// No alarms until tomorrow.
    var mutedForToday: Bool = false
    /// The tune is playing (shows Stop Sound).
    var isPlaying: Bool = false

    var indicator: StatusItemDisplay.Indicator {
        if !alarmsEnabled { return .alarmsOff }
        if mutedForToday { return .mutedToday }
        return .normal
    }
}

extension StatusMenuModel.Meeting {
    /// "9:30 AM" in the user's locale and 12/24-hour preference.
    func timeText(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = locale
        style.timeZone = timeZone
        return start.formatted(style)
    }

    /// Row title, e.g. "9:30 AM  Design Review".
    func menuTitle(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        "\(timeText(locale: locale, timeZone: timeZone))  \(title)"
    }
}

/// Placeholder meetings so the menu can be seen before the calendar is wired in.
enum StubMeetings {
    /// A few meetings later today, relative to `now`; none that would fall on
    /// another day.
    static func rest(ofDayAfter now: Date, calendar: Calendar = .autoupdatingCurrent) -> [StatusMenuModel.Meeting] {
        let candidates: [(String, String, TimeInterval)] = [
            ("stub-standup", "Standup", 25 * 60),
            ("stub-design", "Design Review", 2 * 3600),
            ("stub-planning", "Sprint Planning", 4 * 3600 + 30 * 60),
        ]
        return candidates.compactMap { id, title, offset in
            let start = now.addingTimeInterval(offset)
            guard calendar.isDate(start, inSameDayAs: now) else { return nil }
            return StatusMenuModel.Meeting(id: id, title: title, start: start)
        }
    }
}
