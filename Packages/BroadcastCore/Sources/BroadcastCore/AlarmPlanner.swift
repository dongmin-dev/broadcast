import Foundation

public enum FlashStyle: Sendable, Equatable {
    case none
    case slow
    case fast
}

public enum AudioCommand: Sendable, Equatable {
    case none
    case play(offset: TimeInterval, meetingID: Meeting.ID)
    case keepPlaying(meetingID: Meeting.ID)

    public var meetingID: Meeting.ID? {
        switch self {
        case .none: nil
        case .play(_, let id), .keepPlaying(let id): id
        }
    }
}

public struct AlarmPlannerState: Codable, Sendable, Equatable, Hashable {
    public enum Decision: String, Codable, Sendable {
        case sound
        case silent
    }

    public struct Entry: Codable, Sendable, Equatable, Hashable {
        public var decision: Decision
        public var start: Date
        public var expires: Date
    }

    public private(set) var entries: [Meeting.ID: Entry]

    public init() { entries = [:] }

    public func decision(for meetingID: Meeting.ID) -> Decision? {
        entries[meetingID]?.decision
    }

    func entry(for meeting: Meeting) -> Entry? {
        guard let e = entries[meeting.id], e.start == meeting.start else { return nil }
        return e
    }

    mutating func record(_ decision: Decision, for meeting: Meeting, expires: Date) {
        entries[meeting.id] = Entry(decision: decision, start: meeting.start, expires: expires)
    }

    mutating func prune(now: Date) {
        entries = entries.filter { $0.value.expires > now }
    }
}

public struct AlarmPresentation: Sendable, Equatable {
    public var text: String?
    public var flash: FlashStyle
    public var audio: AudioCommand
    public var nextMeeting: Meeting?
    public var nextWakeDate: Date?
    public var focusedMeetingID: Meeting.ID?
    public var state: AlarmPlannerState

    public init(
        text: String? = nil,
        flash: FlashStyle = .none,
        audio: AudioCommand = .none,
        nextMeeting: Meeting? = nil,
        nextWakeDate: Date? = nil,
        focusedMeetingID: Meeting.ID? = nil,
        state: AlarmPlannerState = AlarmPlannerState()
    ) {
        self.text = text
        self.flash = flash
        self.audio = audio
        self.nextMeeting = nextMeeting
        self.nextWakeDate = nextWakeDate
        self.focusedMeetingID = focusedMeetingID
        self.state = state
    }

    public var isIdle: Bool { text == nil }
}

public struct TodayMeeting: Sendable, Equatable, Identifiable {
    public var meeting: Meeting
    public var isSnoozed: Bool
    public var isLive: Bool
    public var id: Meeting.ID { meeting.id }

    public init(meeting: Meeting, isSnoozed: Bool, isLive: Bool) {
        self.meeting = meeting
        self.isSnoozed = isSnoozed
        self.isLive = isLive
    }
}

public enum AlarmPlanner {
    public static let slowFlashThreshold: TimeInterval = 8
    public static let fastFlashThreshold: TimeInterval = 3
    public static let liveDuration: TimeInterval = 30
    public static let maxTitleLength = 30
    public static let untitledTitle = "Meeting"

    static let floatingPointTolerance: TimeInterval = 1e-6

    public static func presentation(
        meetings: [Meeting],
        now: Date,
        beatOffset: TimeInterval,
        duration: TimeInterval,
        settings: AlarmSettings = AlarmSettings(),
        state: AlarmPlannerState = AlarmPlannerState(),
        playingMeetingID: Meeting.ID? = nil
    ) -> AlarmPresentation {
        let beat = max(beatOffset, 0)
        let tail = max(duration - beat, 0)
        let qualifying = sortedQualifying(meetings)

        var state = state
        state.prune(now: now)

        var result = AlarmPresentation(nextMeeting: qualifying.first { $0.start > now })

        let alarmsOn = settings.alarmsEnabled && !settings.isMuted(at: now)
        if let mutedThrough = settings.mutedThrough, settings.alarmsEnabled, mutedThrough > now {
            result.nextWakeDate = mutedThrough
        }
        let hasAlarmWindow = beat > 0
        guard alarmsOn, hasAlarmWindow else {
            result.state = state
            if alarmsOn {
                applyLive(&result, qualifying, now: now, settings: settings)
                result.nextWakeDate = wakeCandidates(qualifying, now: now, beat: 0, tail: 0, settings: settings).min()
            }
            return result
        }

        let decisions = decide(qualifying, beat: beat, tail: tail, settings: settings, state: state)

        var countdownStart: Date?
        func windowStart(_ m: Meeting) -> Date { m.start.addingTimeInterval(-beat) }
        func inWindow(_ m: Meeting) -> Bool { windowStart(m) <= now && now < m.start }

        rememberDecisionsOfAlarmsUnderway(qualifying, decisions, now: now, beat: beat, tail: tail, in: &state)

        let owner = zip(qualifying, decisions).first { m, d in
            d == .sound && windowStart(m) <= now && now < m.start.addingTimeInterval(tail)
        }?.0

        if let owner, now < owner.start {
            let remaining = owner.start.timeIntervalSince(now)
            let elapsed = beat - remaining
            result.text = "\(displayTitle(owner.title)) in \(formatMinutesSeconds(countdownSeconds(remaining)))"
            result.flash = flashStyle(remaining: remaining)
            result.audio = owner.id == playingMeetingID
                ? .keepPlaying(meetingID: owner.id)
                : .play(offset: playbackOffset(elapsedInWindow: elapsed), meetingID: owner.id)
            result.focusedMeetingID = owner.id
            countdownStart = owner.start
        } else {
            if let ringingOutOwner = owner { result.audio = .keepPlaying(meetingID: ringingOutOwner.id) }
            if let (quiet, _) = zip(qualifying, decisions).first(where: { m, d in d == .silent && inWindow(m) }) {
                let seconds = countdownSeconds(quiet.start.timeIntervalSince(now))
                result.text = "\(displayTitle(quiet.title)) in \(seconds) \(seconds == 1 ? "second" : "seconds")..."
                result.focusedMeetingID = quiet.id
                countdownStart = quiet.start
            } else {
                applyLive(&result, qualifying, now: now, settings: settings)
            }
        }

        var candidates = wakeCandidates(qualifying, now: now, beat: beat, tail: tail, settings: settings)
        if let start = countdownStart {
            candidates.append(nextCountdownTick(countingDownTo: start, now: now))
        }
        if let wake = result.nextWakeDate { candidates.append(wake) }
        result.nextWakeDate = candidates.filter { $0 > now }.min()
        result.state = state
        return result
    }

    public static func todayMeetings(
        meetings: [Meeting],
        now: Date,
        settings: AlarmSettings = AlarmSettings(),
        calendar: Calendar = .current
    ) -> [TodayMeeting] {
        let endOfDay = AlarmSettings.endOfDay(containing: now, calendar: calendar)
        return meetings
            .filter { $0.start < endOfDay && now < $0.start.addingTimeInterval(liveDuration) && $0.isQualifying }
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
            .map { TodayMeeting(meeting: $0, isSnoozed: settings.isSnoozed($0.id), isLive: $0.start <= now) }
    }

    static func sortedQualifying(_ meetings: [Meeting]) -> [Meeting] {
        meetings
            .filter(\.isQualifying)
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    static func decide(
        _ qualifying: [Meeting], beat: TimeInterval, tail: TimeInterval,
        settings: AlarmSettings, state: AlarmPlannerState
    ) -> [AlarmPlannerState.Decision?] {
        var decisions: [AlarmPlannerState.Decision?] = []
        decisions.reserveCapacity(qualifying.count)
        var countStartedByWindowStart = 0
        var latestEndOfStartedMeetings = Date.distantPast
        var lastSoundingTuneRingsOutAt = Date.distantPast
        for m in qualifying {
            let windowStart = m.start.addingTimeInterval(-beat)
            while countStartedByWindowStart < qualifying.count, qualifying[countStartedByWindowStart].start <= windowStart {
                latestEndOfStartedMeetings = max(latestEndOfStartedMeetings, qualifying[countStartedByWindowStart].end)
                countStartedByWindowStart += 1
            }
            guard !settings.isSnoozed(m.id) else { decisions.append(nil); continue }
            let decision: AlarmPlannerState.Decision
            if let remembered = state.entry(for: m) {
                decision = remembered.decision
            } else {
                let otherMeetingInProgress = windowStart < latestEndOfStartedMeetings
                let otherTunePlaying = windowStart < lastSoundingTuneRingsOutAt
                decision = otherMeetingInProgress || otherTunePlaying ? .silent : .sound
            }
            if decision == .sound {
                lastSoundingTuneRingsOutAt = max(lastSoundingTuneRingsOutAt, m.start.addingTimeInterval(tail))
            }
            decisions.append(decision)
        }
        return decisions
    }

    static func rememberDecisionsOfAlarmsUnderway(
        _ qualifying: [Meeting], _ decisions: [AlarmPlannerState.Decision?],
        now: Date, beat: TimeInterval, tail: TimeInterval, in state: inout AlarmPlannerState
    ) {
        for (m, decision) in zip(qualifying, decisions) {
            guard let decision, state.entry(for: m) == nil else { continue }
            let alarmOver = decision == .sound ? m.start.addingTimeInterval(tail) : m.start
            if m.start.addingTimeInterval(-beat) <= now && now < alarmOver {
                state.record(decision, for: m, expires: alarmOver)
            }
        }
    }

    static func playbackOffset(elapsedInWindow elapsed: TimeInterval) -> TimeInterval {
        elapsed < floatingPointTolerance ? 0 : elapsed
    }

    static func nextCountdownTick(countingDownTo start: Date, now: Date) -> Date {
        start.addingTimeInterval(-TimeInterval(countdownSeconds(start.timeIntervalSince(now)) - 1))
    }

    static func applyLive(_ result: inout AlarmPresentation, _ qualifying: [Meeting], now: Date, settings: AlarmSettings) {
        if let live = qualifying.last(where: {
            $0.start <= now && now < $0.start.addingTimeInterval(liveDuration) && !settings.isSnoozed($0.id)
        }) {
            result.text = "\(displayTitle(live.title)) is live!"
            result.focusedMeetingID = live.id
        }
    }

    static func wakeCandidates(_ qualifying: [Meeting], now: Date, beat: TimeInterval, tail: TimeInterval,
                               settings: AlarmSettings) -> [Date] {
        var candidates: [Date] = []
        for m in qualifying where !settings.isSnoozed(m.id) {
            if beat > 0 { candidates.append(m.start.addingTimeInterval(-beat)) }
            candidates.append(m.start)
            if tail > 0 { candidates.append(m.start.addingTimeInterval(tail)) }
            candidates.append(m.start.addingTimeInterval(liveDuration))
        }
        return candidates.filter { $0 > now }
    }

    public static func flashStyle(remaining: TimeInterval) -> FlashStyle {
        if remaining <= fastFlashThreshold + floatingPointTolerance { return .fast }
        if remaining <= slowFlashThreshold + floatingPointTolerance { return .slow }
        return .none
    }

    public static func displayTitle(_ title: String) -> String {
        let trimmed = title
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return untitledTitle }
        guard trimmed.count > maxTitleLength else { return trimmed }
        let head = trimmed.prefix(maxTitleLength - 1).trimmingCharacters(in: .whitespaces)
        return head + "…"
    }

    static func countdownSeconds(_ remaining: TimeInterval) -> Int {
        max(0, Int((remaining - floatingPointTolerance).rounded(.up)))
    }

    static func formatMinutesSeconds(_ seconds: Int) -> String {
        let s = seconds % 60
        return "\(seconds / 60):" + (s < 10 ? "0\(s)" : "\(s)")
    }
}
