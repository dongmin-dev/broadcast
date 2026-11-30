import BroadcastCore
import Foundation

@MainActor
protocol AlarmTimer: AnyObject {
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void)
    func cancel()
}

@MainActor
final class TaskAlarmTimer: AlarmTimer {
    private var task: Task<Void, Never>?

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        task?.cancel()
        task = Task {
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            action()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    isolated deinit {
        task?.cancel()
    }
}

@MainActor
final class AlarmEngine {
    nonisolated static let audioClockTolerance: TimeInterval = 2
    nonisolated static let countdownRefreshInterval: TimeInterval = 1
    nonisolated static let tickSlack: TimeInterval = 0.002
    nonisolated static let testAlarmCountdown: TimeInterval = 10
    nonisolated static let testAlarmTitle = "Test Alarm"
    nonisolated static let minimumTestRingOut: TimeInterval = 5

    struct TestAlarm: Equatable {
        var meeting: Meeting
        var endsAt: Date
    }

    private let audio: (any AlarmAudio)?
    private let settings: SettingsStore
    private let now: @MainActor () -> Date
    private let calendar: @MainActor () -> Calendar
    private let timer: any AlarmTimer

    private(set) var meetings: [Meeting] = []
    private(set) var display: StatusItemDisplay = .idle
    private(set) var scheduledDelay: TimeInterval?
    private(set) var testAlarm: TestAlarm?
    private var sounding: Meeting?
    private var playbackStartOffset: TimeInterval?
    private var publishedPlaying = false

    private var soundingMeetingID: Meeting.ID? { sounding?.id }

    var onChange: (@MainActor () -> Void)?

    init(
        audio: (any AlarmAudio)?,
        settings: SettingsStore,
        timer: any AlarmTimer = TaskAlarmTimer(),
        now: @escaping @MainActor () -> Date = { Date.now },
        calendar: @escaping @MainActor () -> Calendar = { Calendar.autoupdatingCurrent }
    ) {
        self.audio = audio
        self.settings = settings
        self.timer = timer
        self.now = now
        self.calendar = calendar
    }

    var isPlaying: Bool { audio?.isPlaying ?? false }
    var finalBeatOffset: TimeInterval { audio?.finalBeatOffset ?? 0 }
    var tuneDuration: TimeInterval { audio?.duration ?? 0 }
    var alarmSettings: AlarmSettings { settings.alarmSettings }
    var isMutedForToday: Bool { settings.alarmSettings.isMuted(at: now()) }

    var indicator: StatusItemDisplay.Indicator {
        if !settings.alarmSettings.alarmsEnabled { return .alarmsOff }
        if isMutedForToday { return .mutedToday }
        return .normal
    }

    func todayMeetings() -> [TodayMeeting] {
        AlarmPlanner.todayMeetings(meetings: meetings, now: now(), settings: settings.alarmSettings,
                                   calendar: calendar())
    }

    func setMeetings(_ meetings: [Meeting]) {
        self.meetings = meetings
        evaluate()
    }

    func toggleSnooze(meetingID: Meeting.ID) {
        settings.alarmSettings.toggleSnooze(meetingID)
        evaluateAndPublish()
    }

    func setMutedForRestOfToday(_ muted: Bool) {
        if muted {
            settings.alarmSettings.muteRestOfDay(now: now(), calendar: calendar())
        } else {
            settings.alarmSettings.unmute()
        }
        evaluateAndPublish()
    }

    func setAlarmsEnabled(_ enabled: Bool) {
        settings.alarmSettings.alarmsEnabled = enabled
        evaluateAndPublish()
    }

    func stopSound() {
        if testAlarm != nil {
            testAlarm = nil
            sounding = nil
        }
        audio?.stop()
        playbackStartOffset = nil
        evaluateAndPublish()
    }

    private func evaluateAndPublish() {
        evaluate()
        onChange?()
    }

    func startTestAlarm(title: String = testAlarmTitle, countdown: TimeInterval = testAlarmCountdown) {
        let start = now().addingTimeInterval(countdown)
        let meeting = Meeting(
            id: "broadcast.test-alarm.\(UUID().uuidString)", title: title, start: start,
            end: start.addingTimeInterval(AlarmPlanner.liveDuration), conferenceURL: Self.testAlarmLink)
        let ringOut = max(tuneDuration - finalBeatOffset, Self.minimumTestRingOut)
        testAlarm = TestAlarm(meeting: meeting, endsAt: start.addingTimeInterval(ringOut))
        evaluate()
    }

    private static let testAlarmLink = URL(string: "https://meet.google.com/broadcast-test-alarm")

    func evaluate() {
        let wallNow = now()
        pruneSettings(at: wallNow)
        let clockNow = alarmClockNow(wallNow: wallNow)

        var result = AlarmPlanner.presentation(
            meetings: meetings, now: clockNow, beatOffset: finalBeatOffset, duration: tuneDuration,
            settings: settings.alarmSettings, state: settings.plannerState, playingMeetingID: soundingMeetingID)
        settings.plannerState = result.state

        if let test = testAlarm {
            let realAlarmActive = !result.isIdle || result.audio != .none
            if realAlarmActive || wallNow >= test.endsAt {
                testAlarm = nil
            } else {
                result = AlarmPlanner.presentation(
                    meetings: [test.meeting], now: clockNow, beatOffset: finalBeatOffset, duration: tuneDuration,
                    playingMeetingID: soundingMeetingID)
            }
        }

        apply(result.audio, wallNow: wallNow)
        scheduleNextEvaluation(after: result, clockNow: clockNow, wallNow: wallNow)
        publish(StatusItemDisplay(text: result.text, flash: StatusItemDisplay.Flash(result.flash), indicator: indicator))
    }

    private func pruneSettings(at wallNow: Date) {
        var pruned = settings.alarmSettings
        pruned.prune(meetings: meetings, now: wallNow)
        settings.alarmSettings = pruned
    }

    private func currentSoundingMeeting() -> Meeting? {
        guard let sounding else { return nil }
        return meetings.first { $0.id == sounding.id } ?? sounding
    }

    private func heardPosition(of audio: any AlarmAudio) -> TimeInterval {
        max(audio.audiblePosition, playbackStartOffset ?? 0)
    }

    private func alarmClockNow(wallNow: Date) -> Date {
        guard let audio, audio.isPlaying, playbackStartOffset != nil, let sounding = currentSoundingMeeting()
        else { return wallNow }
        let audioNow = sounding.start.addingTimeInterval(heardPosition(of: audio) - audio.finalBeatOffset)
        guard abs(audioNow.timeIntervalSince(wallNow)) <= Self.audioClockTolerance else { return wallNow }
        return audioNow
    }

    private func apply(_ command: AudioCommand, wallNow: Date) {
        switch command {
        case .none:
            guard sounding != nil else { return }
            if let audio, audio.isPlaying, !isRingingOutNaturally(wallNow: wallNow) { audio.stop() }
            sounding = nil
            playbackStartOffset = nil
        case .play(let offset, let id):
            let started = audio?.play(fromOffset: offset) ?? false
            sounding = (meetings + [testAlarm?.meeting].compactMap { $0 }).first { $0.id == id }
            playbackStartOffset = started ? offset : nil
        case .keepPlaying(let id):
            resyncIfDrifted(meetingID: id, wallNow: wallNow)
        }
    }

    private func isRingingOutNaturally(wallNow: Date) -> Bool {
        guard let sounding = currentSoundingMeeting() else { return false }
        let naturalEnd = sounding.start.addingTimeInterval(tuneDuration - finalBeatOffset)
        return naturalEnd.timeIntervalSince(wallNow) <= Self.audioClockTolerance
    }

    private func resyncIfDrifted(meetingID: Meeting.ID, wallNow: Date) {
        guard let audio, audio.isPlaying, soundingMeetingID == meetingID, playbackStartOffset != nil,
              let sounding = currentSoundingMeeting(), wallNow < sounding.start
        else { return }
        let expected = audio.finalBeatOffset - sounding.start.timeIntervalSince(wallNow)
        guard abs(heardPosition(of: audio) - expected) > Self.audioClockTolerance else { return }
        playbackStartOffset = audio.play(fromOffset: expected) ? expected : nil
    }

    private func scheduleNextEvaluation(after result: AlarmPresentation, clockNow: Date, wallNow: Date) {
        var delays: [TimeInterval] = []
        if let wake = result.nextWakeDate { delays.append(wake.timeIntervalSince(clockNow)) }
        if result.text != nil || isPlaying { delays.append(Self.countdownRefreshInterval) }
        if let test = testAlarm { delays.append(test.endsAt.timeIntervalSince(wallNow)) }
        guard let soonest = delays.min() else {
            timer.cancel()
            scheduledDelay = nil
            return
        }
        let delay = max(soonest, 0) + Self.tickSlack
        scheduledDelay = delay
        timer.schedule(after: delay) { [weak self] in self?.evaluate() }
    }

    private func publish(_ newDisplay: StatusItemDisplay) {
        let playing = isPlaying
        guard newDisplay != display || playing != publishedPlaying else { return }
        display = newDisplay
        publishedPlaying = playing
        onChange?()
    }
}

extension StatusItemDisplay.Flash {
    init(_ style: FlashStyle) {
        switch style {
        case .none: self = .none
        case .slow: self = .slow
        case .fast: self = .fast
        }
    }
}
