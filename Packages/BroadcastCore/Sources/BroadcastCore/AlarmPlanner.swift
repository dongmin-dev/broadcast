import Foundation

/// How the menu-bar item's background flashes (solid red). The text itself never flashes.
public enum FlashStyle: Sendable, Equatable {
    case none
    /// Slow red background flash (remaining <= `AlarmPlanner.slowFlashThreshold`).
    case slow
    /// Fast red background flash (remaining <= `AlarmPlanner.fastFlashThreshold`).
    case fast
}

/// What the audio player should be doing.
public enum AudioCommand: Sendable, Equatable {
    /// No tune should be playing. Stop any tune that is still playing.
    case none
    /// The tune for `meetingID` should be playing. If it is not already playing for that
    /// meeting, start it `offset` seconds into the file (so the final beat lands on the
    /// meeting start). If it already plays for that meeting, leave it alone (never restart).
    /// Only returned before the meeting start.
    case play(offset: TimeInterval, meetingID: Meeting.ID)
    /// Let the tune for `meetingID` go on if it is playing; never start or restart it.
    /// Returned before the start when `playingMeetingID` is that meeting, and from the start
    /// until the tune has rung out (`start + duration - beatOffset`). Stop a tune that
    /// belongs to another meeting.
    case keepPlaying(meetingID: Meeting.ID)

    /// The meeting whose tune should be playing, if any.
    public var meetingID: Meeting.ID? {
        switch self {
        case .none: nil
        case .play(_, let id), .keepPlaying(let id): id
        }
    }
}

/// What the planner remembers between calls.
///
/// Contract: pass the `state` of the previous `AlarmPresentation` into the next
/// `presentation` call (start with `AlarmPlannerState()`; persisting it across launches is
/// optional). Whether a meeting's alarm sounds or is a silent back-to-back countdown is
/// decided from the calendar as of the moment the planner first sees the meeting inside its
/// alarm window, and then kept until that alarm is over, even if a later calendar refresh
/// drops the meeting that caused the decision. Without the state the planner still works,
/// but recomputes the decision from whatever `meetings` contains on each call.
public struct AlarmPlannerState: Codable, Sendable, Equatable, Hashable {
    public enum Decision: String, Codable, Sendable {
        /// The meeting owns the tune.
        case sound
        /// Back-to-back: silent countdown, no flash.
        case silent
    }

    public struct Entry: Codable, Sendable, Equatable, Hashable {
        public var decision: Decision
        /// The meeting start the decision was made for; a rescheduled meeting is decided anew.
        public var start: Date
        /// When the entry stops mattering and is dropped.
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

/// What the menu-bar item shows and plays at a given instant.
public struct AlarmPresentation: Sendable, Equatable {
    /// Menu-bar text. `nil` means icon only (idle).
    public var text: String?
    /// Red background flash; `.none` is the normal look.
    public var flash: FlashStyle
    public var audio: AudioCommand
    /// The next qualifying meeting that has not started yet (`start > now`), for the menu.
    /// Snoozed or muted meetings are included (the menu shows their state).
    public var nextMeeting: Meeting?
    /// When the app must call `presentation` again. `nil` = nothing scheduled (re-evaluate
    /// when the meetings or settings change).
    public var nextWakeDate: Date?
    /// The meeting the text is about, if any.
    public var focusedMeetingID: Meeting.ID?
    /// Pass this into the next `presentation` call (see `AlarmPlannerState`).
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

/// One row of today's meeting list in the menu.
public struct TodayMeeting: Sendable, Equatable, Identifiable {
    public var meeting: Meeting
    public var isSnoozed: Bool
    /// Started less than `AlarmPlanner.liveDuration` ago.
    public var isLive: Bool
    public var id: Meeting.ID { meeting.id }

    public init(meeting: Meeting, isSnoozed: Bool, isLive: Bool) {
        self.meeting = meeting
        self.isSnoozed = isSnoozed
        self.isLive = isLive
    }
}

/// Pure planner: meetings + now + tune timing + settings + state -> what to show and play.
///
/// Tune timing: the final beat is `beatOffset` seconds into a file of `duration` seconds.
/// The alarm window of a qualifying meeting is `[start - beatOffset, start)`; its tune rings
/// out until `start + (duration - beatOffset)` (the tail).
///
/// A meeting owns the sound if, at the instant its window begins, no other qualifying meeting
/// is in progress (by the calendar, snoozed ones included) and no other meeting's tune is
/// playing (window or tail, of a meeting whose alarm is allowed). Otherwise it gets a silent,
/// non-flashing back-to-back countdown.
public enum AlarmPlanner {
    /// Flash slowly once remaining time is at most this.
    public static let slowFlashThreshold: TimeInterval = 8
    /// Flash fast once remaining time is at most this.
    public static let fastFlashThreshold: TimeInterval = 3
    /// How long "<title> is live!" is shown after the start.
    public static let liveDuration: TimeInterval = 30
    /// Maximum number of characters of the title shown in the menu bar (including the ellipsis).
    public static let maxTitleLength = 30
    /// Shown when a meeting has an empty title.
    public static let untitledTitle = "Meeting"

    /// Absorbs floating-point noise when converting remaining time to whole seconds.
    static let epsilon: TimeInterval = 1e-6

    /// - Parameters:
    ///   - meetings: All known meetings, in any order; non-qualifying ones are ignored.
    ///   - now: The current instant.
    ///   - beatOffset: Seconds from the start of the tune file to its final beat.
    ///   - duration: Length of the tune file in seconds.
    ///   - settings: Master switch, mute and snoozes.
    ///   - state: The `state` of the previous presentation (see `AlarmPlannerState`).
    ///   - playingMeetingID: The meeting whose tune the player is currently playing, if the
    ///     caller tracks it. When it equals the sound owner before the start, `.keepPlaying`
    ///     is returned instead of `.play`.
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
        guard alarmsOn, beat > 0 else {
            result.state = state
            if beat <= 0, alarmsOn {
                // No alarm window: only the live text can show.
                applyLive(&result, qualifying, now: now, settings: settings)
                result.nextWakeDate = wakeCandidates(qualifying, now: now, beat: 0, tail: 0, settings: settings).min()
            }
            return result
        }

        let decisions = decide(qualifying, beat: beat, tail: tail, settings: settings, state: state)

        var countdownStart: Date?
        func windowStart(_ m: Meeting) -> Date { m.start.addingTimeInterval(-beat) }
        func inWindow(_ m: Meeting) -> Bool { windowStart(m) <= now && now < m.start }

        // Remember decisions for alarms in progress.
        for (m, d) in zip(qualifying, decisions) where d != nil && state.entry(for: m) == nil {
            let expires = d == .sound ? m.start.addingTimeInterval(tail) : m.start
            if windowStart(m) <= now && now < max(expires, m.start) {
                state.record(d!, for: m, expires: max(expires, m.start))
            }
        }

        let owner = zip(qualifying, decisions).first { m, d in
            d == .sound && windowStart(m) <= now && now < m.start.addingTimeInterval(tail)
        }?.0

        if let owner, now < owner.start {
            let remaining = owner.start.timeIntervalSince(now)
            let elapsed = beat - remaining
            result.text = "\(displayTitle(owner.title)) in \(formatMinutesSeconds(wholeSeconds(remaining)))"
            result.flash = flashStyle(remaining: remaining)
            result.audio = owner.id == playingMeetingID
                ? .keepPlaying(meetingID: owner.id)
                // Snap floating-point noise at the window start to exactly 0.
                : .play(offset: elapsed < epsilon ? 0 : elapsed, meetingID: owner.id)
            result.focusedMeetingID = owner.id
            countdownStart = owner.start
        } else {
            if let owner { result.audio = .keepPlaying(meetingID: owner.id) } // tail
            if let (quiet, _) = zip(qualifying, decisions).first(where: { m, d in d == .silent && inWindow(m) }) {
                let seconds = wholeSeconds(quiet.start.timeIntervalSince(now))
                result.text = "\(displayTitle(quiet.title)) in \(seconds) \(seconds == 1 ? "second" : "seconds")..."
                result.focusedMeetingID = quiet.id
                countdownStart = quiet.start
            } else {
                applyLive(&result, qualifying, now: now, settings: settings)
            }
        }

        var candidates = wakeCandidates(qualifying, now: now, beat: beat, tail: tail, settings: settings)
        if let start = countdownStart {
            // When the displayed whole-second count ticks down.
            let seconds = wholeSeconds(start.timeIntervalSince(now))
            candidates.append(start.addingTimeInterval(-TimeInterval(seconds - 1)))
        }
        if let wake = result.nextWakeDate { candidates.append(wake) }
        result.nextWakeDate = candidates.filter { $0 > now }.min()
        result.state = state
        return result
    }

    /// Today's meetings for the menu: qualifying meetings that have not started yet or are in
    /// their live period, starting before the end of the local day containing `now`, sorted
    /// by start, each with its snoozed state. Tomorrow's meetings never appear.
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

    // MARK: - Internals

    static func sortedQualifying(_ meetings: [Meeting]) -> [Meeting] {
        meetings
            .filter(\.isQualifying)
            .sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }

    /// Sound decision per qualifying meeting (`nil` = alarm not allowed: snoozed). One sweep
    /// over the meetings sorted by start, O(n): window starts are in the same order as starts.
    static func decide(
        _ qualifying: [Meeting], beat: TimeInterval, tail: TimeInterval,
        settings: AlarmSettings, state: AlarmPlannerState
    ) -> [AlarmPlannerState.Decision?] {
        var decisions: [AlarmPlannerState.Decision?] = []
        decisions.reserveCapacity(qualifying.count)
        var j = 0                                    // meetings[..<j] start at or before the current window start
        var latestEnd = Date.distantPast             // latest end among them (calendar, snoozed included)
        var soundEnd = Date.distantPast              // when the latest sounding tune has rung out
        for m in qualifying {
            let windowStart = m.start.addingTimeInterval(-beat)
            while j < qualifying.count, qualifying[j].start <= windowStart {
                latestEnd = max(latestEnd, qualifying[j].end)
                j += 1
            }
            guard !settings.isSnoozed(m.id) else { decisions.append(nil); continue }
            let decision: AlarmPlannerState.Decision
            if let remembered = state.entry(for: m) {
                decision = remembered.decision
            } else {
                // m itself starts after its window start, so it is never among meetings[..<j].
                let otherInProgress = windowStart < latestEnd
                let tunePlaying = windowStart < soundEnd
                decision = otherInProgress || tunePlaying ? .silent : .sound
            }
            if decision == .sound { soundEnd = max(soundEnd, m.start.addingTimeInterval(tail)) }
            decisions.append(decision)
        }
        return decisions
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

    /// The flash style for a sounding alarm with `remaining` seconds to go.
    public static func flashStyle(remaining: TimeInterval) -> FlashStyle {
        if remaining <= fastFlashThreshold + epsilon { return .fast }
        if remaining <= slowFlashThreshold + epsilon { return .slow }
        return .none
    }

    /// The title as shown in the menu bar: trimmed, and truncated with "…" to `maxTitleLength`.
    public static func displayTitle(_ title: String) -> String {
        let trimmed = title
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return untitledTitle }
        guard trimmed.count > maxTitleLength else { return trimmed }
        let head = trimmed.prefix(maxTitleLength - 1).trimmingCharacters(in: .whitespaces)
        return head + "…"
    }

    /// Remaining time rounded up to whole seconds (a countdown shows 0:01 until the start).
    static func wholeSeconds(_ remaining: TimeInterval) -> Int {
        max(0, Int((remaining - epsilon).rounded(.up)))
    }

    /// `m:ss`, e.g. 16 -> "0:16", 95 -> "1:35".
    static func formatMinutesSeconds(_ seconds: Int) -> String {
        let s = seconds % 60
        return "\(seconds / 60):" + (s < 10 ? "0\(s)" : "\(s)")
    }
}
