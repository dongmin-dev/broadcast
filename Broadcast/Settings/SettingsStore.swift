import BroadcastCore
import Foundation
import Observation

@MainActor
@Observable
final class SettingsStore {
    enum Key {
        static let alarmSettings = "alarmSettings"
        static let plannerState = "alarmPlannerState"
        static let watchedCalendarIDs = "watchedCalendarIDs"
        static let volume = "alarmVolume"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let cachedMeetings = "cachedMeetings"
        static let accountDataOwner = "accountDataOwnerCredential"
        static let legacyAccountDataOwner = "accountDataOwner"
        static let cachedMeetingCopies = "cachedMeetingCopies"
        static let legacyCachedMeetingCalendars = "cachedMeetingCalendars"
        static let legacyAlarmsEnabled = "alarmsEnabled"
        static let legacyMutedDay = "alarmsMutedDay"
    }

    static let volumeRange: ClosedRange<Float> = 0...1

    @ObservationIgnored private let defaults: UserDefaults

    private var storedAlarmSettings: AlarmSettings
    private var storedPlannerState: AlarmPlannerState
    private var storedWatchedCalendarIDs: Set<String>?
    private var storedVolume: Float
    private var storedHasCompletedOnboarding: Bool
    private var storedCachedMeetings: [Meeting]
    private var storedAccountDataOwner: CredentialIdentity?
    private var storedCachedMeetingCopies: [Meeting.ID: [MeetingMapping.CalendarCopy]]

    var alarmSettings: AlarmSettings {
        get { storedAlarmSettings }
        set {
            guard newValue != storedAlarmSettings else { return }
            storedAlarmSettings = newValue
            store(newValue, forKey: Key.alarmSettings)
        }
    }

    var plannerState: AlarmPlannerState {
        get { storedPlannerState }
        set {
            guard newValue != storedPlannerState else { return }
            storedPlannerState = newValue
            store(newValue, forKey: Key.plannerState)
        }
    }

    var watchedCalendarIDs: Set<String>? {
        get { storedWatchedCalendarIDs }
        set {
            guard newValue != storedWatchedCalendarIDs else { return }
            storedWatchedCalendarIDs = newValue
            if let newValue {
                defaults.set(newValue.sorted(), forKey: Key.watchedCalendarIDs)
            } else {
                defaults.removeObject(forKey: Key.watchedCalendarIDs)
            }
        }
    }

    var volume: Float {
        get { storedVolume }
        set {
            let clamped = Self.clampedVolume(newValue)
            guard clamped != storedVolume else { return }
            storedVolume = clamped
            defaults.set(clamped, forKey: Key.volume)
        }
    }

    var hasCompletedOnboarding: Bool {
        get { storedHasCompletedOnboarding }
        set {
            guard newValue != storedHasCompletedOnboarding else { return }
            storedHasCompletedOnboarding = newValue
            defaults.set(newValue, forKey: Key.hasCompletedOnboarding)
        }
    }

    var cachedMeetings: [Meeting] {
        get { storedCachedMeetings }
        set {
            guard newValue != storedCachedMeetings else { return }
            storedCachedMeetings = newValue
            store(newValue.map(StoredMeeting.init), forKey: Key.cachedMeetings)
        }
    }

    var cachedMeetingCopies: [Meeting.ID: [MeetingMapping.CalendarCopy]] {
        get { storedCachedMeetingCopies }
        set {
            guard newValue != storedCachedMeetingCopies else { return }
            storedCachedMeetingCopies = newValue
            store(newValue, forKey: Key.cachedMeetingCopies)
        }
    }

    var accountDataOwner: CredentialIdentity? {
        get { storedAccountDataOwner }
        set {
            guard newValue != storedAccountDataOwner else { return }
            storedAccountDataOwner = newValue
            if let newValue {
                store(newValue, forKey: Key.accountDataOwner)
            } else {
                defaults.removeObject(forKey: Key.accountDataOwner)
            }
        }
    }

    init(defaults: UserDefaults = .standard, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) {
        self.defaults = defaults
        storedAlarmSettings = Self.load(AlarmSettings.self, from: defaults, key: Key.alarmSettings)
            ?? Self.migratedAlarmSettings(from: defaults, now: now, calendar: calendar)
        storedPlannerState = Self.load(AlarmPlannerState.self, from: defaults, key: Key.plannerState)
            ?? AlarmPlannerState()
        storedWatchedCalendarIDs = (defaults.array(forKey: Key.watchedCalendarIDs) as? [String]).map(Set.init)
        storedVolume = Self.clampedVolume(defaults.object(forKey: Key.volume) as? Float ?? Self.volumeRange.upperBound)
        storedHasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)
        storedCachedMeetings = (Self.load([StoredMeeting].self, from: defaults, key: Key.cachedMeetings) ?? [])
            .map(\.meeting)
        storedAccountDataOwner = Self.load(CredentialIdentity.self, from: defaults, key: Key.accountDataOwner)
        storedCachedMeetingCopies = Self.load([Meeting.ID: [MeetingMapping.CalendarCopy]].self, from: defaults,
                                              key: Key.cachedMeetingCopies) ?? [:]
        if defaults.data(forKey: Key.alarmSettings) == nil { store(storedAlarmSettings, forKey: Key.alarmSettings) }
        defaults.removeObject(forKey: Key.legacyAlarmsEnabled)
        defaults.removeObject(forKey: Key.legacyMutedDay)
        defaults.removeObject(forKey: Key.legacyCachedMeetingCalendars)
        defaults.removeObject(forKey: Key.legacyAccountDataOwner)
    }

    static func migratedAlarmSettings(from defaults: UserDefaults, now: Date, calendar: Calendar) -> AlarmSettings {
        var settings = AlarmSettings()
        if let enabled = defaults.object(forKey: Key.legacyAlarmsEnabled) as? Bool { settings.alarmsEnabled = enabled }
        if let mutedDay = defaults.object(forKey: Key.legacyMutedDay) as? Date {
            let mutedThrough = AlarmSettings.endOfDay(containing: mutedDay, calendar: calendar)
            if now < mutedThrough { settings.mutedThrough = mutedThrough }
        }
        return settings
    }

    private static func clampedVolume(_ value: Float) -> Float {
        guard value.isFinite else { return volumeRange.upperBound }
        return min(max(value, volumeRange.lowerBound), volumeRange.upperBound)
    }

    private static func load<Value: Decodable>(_ type: Value.Type, from defaults: UserDefaults, key: String) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func store(_ value: some Encodable, forKey key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults.set(data, forKey: key)
    }
}

struct StoredMeeting: Codable, Equatable {
    var id: String
    var title: String
    var start: Date
    var end: Date
    var isAllDay: Bool
    var isCancelled: Bool
    var isDeclinedBySelf: Bool
    var conferenceURL: URL?
    var location: String?
    var notes: String?

    init(_ meeting: Meeting) {
        id = meeting.id
        title = meeting.title
        start = meeting.start
        end = meeting.end
        isAllDay = meeting.isAllDay
        isCancelled = meeting.isCancelled
        isDeclinedBySelf = meeting.isDeclinedBySelf
        conferenceURL = meeting.conferenceURL
        location = meeting.location
        notes = meeting.notes
    }

    var meeting: Meeting {
        Meeting(id: id, title: title, start: start, end: end, isAllDay: isAllDay, isCancelled: isCancelled,
                isDeclinedBySelf: isDeclinedBySelf, conferenceURL: conferenceURL, location: location, notes: notes)
    }
}
