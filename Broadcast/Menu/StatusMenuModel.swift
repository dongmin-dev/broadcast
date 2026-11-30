import BroadcastCore
import Foundation

struct StatusMenuModel: Equatable, Sendable {
    struct Meeting: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var start: Date
        var link: URL?
        var isSnoozed: Bool = false
        var isLive: Bool = false
    }

    enum Notice: Equatable, Sendable {
        case notConfigured
        case signedOut
        case offline(lastSynced: Date?)
        case syncFailed(String)
    }

    var meetings: [Meeting] = []
    var notice: Notice?
    var alarmsEnabled: Bool = true
    var mutedForToday: Bool = false
    var isPlaying: Bool = false

    var showsMeetings: Bool {
        switch notice {
        case .notConfigured, .signedOut: !meetings.isEmpty
        default: true
        }
    }
}

extension StatusMenuModel.Meeting {
    init(_ today: TodayMeeting) {
        self.init(id: today.id, title: today.meeting.title, start: today.meeting.start,
                  link: today.meeting.meetingLink, isSnoozed: today.isSnoozed, isLive: today.isLive)
    }

    func timeText(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        StatusMenuModel.timeText(start, locale: locale, timeZone: timeZone)
    }

    func menuTitle(locale: Locale = .autoupdatingCurrent, timeZone: TimeZone = .autoupdatingCurrent) -> String {
        "\(timeText(locale: locale, timeZone: timeZone))  \(AlarmPlanner.displayTitle(title))"
    }
}

extension StatusMenuModel {
    static func timeText(_ date: Date, locale: Locale, timeZone: TimeZone) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.locale = locale
        style.timeZone = timeZone
        return date.formatted(style)
    }

    static func notice(account: AccountModel.Status, problem: SyncProblem?, lastSynced: Date?) -> Notice? {
        switch account {
        case .notConfigured: return .notConfigured
        case .signedOut: return .signedOut
        case .signingIn: return nil
        case .signedIn:
            switch problem {
            case nil: return nil
            case .offline: return .offline(lastSynced: lastSynced)
            case .signInRequired: return .signedOut
            case .failed(let message): return .syncFailed(message)
            }
        }
    }
}
