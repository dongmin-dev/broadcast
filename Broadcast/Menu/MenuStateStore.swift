import Foundation

/// Holds the menu's state, applies the user's toggles and publishes a new
/// `StatusMenuModel` whenever something changes.
///
/// Persisted: the master switch (`alarmsEnabled`) and the day alarms were
/// muted for (`alarmsMutedDay`). Snoozes are in memory and keyed by meeting id.
@MainActor
final class MenuStateStore {
    static let alarmsEnabledKey = "alarmsEnabled"
    static let mutedDayKey = "alarmsMutedDay"

    private let defaults: UserDefaults
    private let calendar: Calendar
    private let now: @MainActor () -> Date
    private var meetings: [StatusMenuModel.Meeting] = []
    private var snoozedIDs: Set<String> = []
    private var isPlaying = false

    /// Called with the new model after every change.
    var onChange: (@MainActor (StatusMenuModel) -> Void)?

    init(defaults: UserDefaults = .standard, calendar: Calendar = .autoupdatingCurrent,
         now: @escaping @MainActor () -> Date = { Date.now }) {
        self.defaults = defaults
        self.calendar = calendar
        self.now = now
        defaults.register(defaults: [Self.alarmsEnabledKey: true])
    }

    var alarmsEnabled: Bool {
        get { defaults.bool(forKey: Self.alarmsEnabledKey) }
        set { defaults.set(newValue, forKey: Self.alarmsEnabledKey); publish() }
    }

    /// True until the end of the day on which it was turned on.
    var mutedForToday: Bool {
        get {
            guard let day = defaults.object(forKey: Self.mutedDayKey) as? Date else { return false }
            return calendar.isDate(day, inSameDayAs: now())
        }
        set {
            if newValue {
                defaults.set(calendar.startOfDay(for: now()), forKey: Self.mutedDayKey)
            } else {
                defaults.removeObject(forKey: Self.mutedDayKey)
            }
            publish()
        }
    }

    func setMeetings(_ meetings: [StatusMenuModel.Meeting]) {
        self.meetings = meetings.sorted { $0.start < $1.start }
        snoozedIDs.formIntersection(meetings.map(\.id))
        publish()
    }

    func toggleSnooze(meetingID: String) {
        if snoozedIDs.remove(meetingID) == nil { snoozedIDs.insert(meetingID) }
        publish()
    }

    func isSnoozed(meetingID: String) -> Bool { snoozedIDs.contains(meetingID) }

    func setPlaying(_ playing: Bool) {
        guard playing != isPlaying else { return }
        isPlaying = playing
        publish()
    }

    var model: StatusMenuModel {
        let current = now()
        let upcoming = meetings
            .filter { $0.start >= current && calendar.isDate($0.start, inSameDayAs: current) }
            .map { meeting in
                var meeting = meeting
                meeting.isSnoozed = snoozedIDs.contains(meeting.id)
                return meeting
            }
        return StatusMenuModel(
            meetings: upcoming, alarmsEnabled: alarmsEnabled, mutedForToday: mutedForToday, isPlaying: isPlaying)
    }

    /// Re-publishes, e.g. when the menu opens or the day changes.
    func publish() {
        onChange?(model)
    }
}
