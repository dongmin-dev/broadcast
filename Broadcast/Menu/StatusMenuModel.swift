import Foundation

struct StatusMenuModel: Equatable, Sendable {
    struct Meeting: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var start: Date
        var isSnoozed: Bool = false
    }

    var meetings: [Meeting] = []
    var alarmsEnabled: Bool = true
    var mutedForToday: Bool = false
    var isPlaying: Bool = false

    var indicator: StatusItemDisplay.Indicator {
        if !alarmsEnabled { return .alarmsOff }
        if mutedForToday { return .mutedToday }
        return .normal
    }
}

extension StatusMenuModel.Meeting {
    func timeText(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = locale
        style.timeZone = timeZone
        return start.formatted(style)
    }

    func menuTitle(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        "\(timeText(locale: locale, timeZone: timeZone))  \(title)"
    }
}

enum StubMeetings {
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
