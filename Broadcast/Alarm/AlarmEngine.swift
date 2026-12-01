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
    nonisolated static let finalBeatTolerance: TimeInterval = 0.05

    struct TestAlarm: Equatable {
        var meeting: Meeting
        var endsAt: Date
    }

    private struct Playback {
        var meeting: Meeting
        var isTest: Bool
        var audibleStartOffset: TimeInterval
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
    private var playback: Playback?
    private var userStoppedMeetingID: Meeting.ID?
    private var publishedPlaying = false

    private var plannerPlayingMeetingID: Meeting.ID? {
        if let userStoppedMeetingID { return userStoppedMeetingID }
        guard let playback, isPlaying else { return nil }
        return playback.meeting.id
    }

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
        audio?.resumeAfterOutputChange = { [weak self] heard in self?.resumeAfterOutputChange(heardPosition: heard) }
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
        if let playback { userStoppedMeetingID = playback.meeting.id }
        playback = nil
        audio?.stop()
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
            settings: settings.alarmSettings, state: settings.plannerState, playingMeetingID: plannerPlayingMeetingID)
        settings.plannerState = result.state

        if let test = testAlarm {
            let realAlarmActive = !result.isIdle || result.audio != .none
            if realAlarmActive || wallNow >= test.endsAt {
                testAlarm = nil
            } else {
                result = AlarmPlanner.presentation(
                    meetings: [test.meeting], now: clockNow, beatOffset: finalBeatOffset, duration: tuneDuration,
                    playingMeetingID: plannerPlayingMeetingID)
            }
        }

        apply(result.audio, wallNow: wallNow, clockNow: clockNow)
        scheduleNextEvaluation(after: result, clockNow: clockNow, wallNow: wallNow)
        publish(StatusItemDisplay(text: result.text, flash: StatusItemDisplay.Flash(result.flash), indicator: indicator))
    }

    private func pruneSettings(at wallNow: Date) {
        var pruned = settings.alarmSettings
        pruned.prune(meetings: meetings, now: wallNow)
        settings.alarmSettings = pruned
    }

    private func meeting(withID id: Meeting.ID) -> Meeting? {
        if let test = testAlarm, test.meeting.id == id { return test.meeting }
        return meetings.first { $0.id == id }
    }

    private func currentMeeting(of playback: Playback) -> Meeting? {
        playback.isTest ? playback.meeting : meetings.first { $0.id == playback.meeting.id }
    }

    private func heardPosition(of audio: any AlarmAudio, since playback: Playback) -> TimeInterval {
        max(audio.audiblePosition, playback.audibleStartOffset)
    }

    private func alarmClockNow(wallNow: Date) -> Date {
        guard let audio, audio.isPlaying, let playback, let meeting = currentMeeting(of: playback),
              meeting.start == playback.meeting.start
        else { return wallNow }
        let heard = heardPosition(of: audio, since: playback)
        let audioNow = meeting.start.addingTimeInterval(heard - audio.finalBeatOffset)
        guard abs(audioNow.timeIntervalSince(wallNow)) <= Self.audioClockTolerance else { return wallNow }
        return audioNow
    }

    private func apply(_ command: AudioCommand, wallNow: Date, clockNow: Date) {
        switch command {
        case .none:
            dropPlaybackUnlessRingingOut(wallNow: wallNow)
            userStoppedMeetingID = nil
        case .play(let offset, let id):
            userStoppedMeetingID = nil
            startPlayback(meetingID: id, audibleOffset: offset)
        case .keepPlaying(let id):
            if let stopped = userStoppedMeetingID, stopped != id { userStoppedMeetingID = nil }
            if stopPlaybackOwned(byAnotherMeetingThan: id) { return }
            if stopCountdownThatMissedItsBeat(meetingID: id, clockNow: clockNow) { return }
            resyncIfDrifted(meetingID: id, wallNow: wallNow)
        }
    }

    private func dropPlaybackUnlessRingingOut(wallNow: Date) {
        guard let current = playback, let audio, audio.isPlaying else {
            playback = nil
            return
        }
        guard !mayRingOut(current, wallNow: wallNow) else { return }
        audio.stop()
        playback = nil
    }

    private func resumeAfterOutputChange(heardPosition: TimeInterval) {
        guard let audio else { return }
        let wallNow = now()
        let finalBeatHeard = heardPosition + Self.finalBeatTolerance >= audio.finalBeatOffset
        if !finalBeatHeard, let current = playback, let meeting = currentMeeting(of: current), wallNow < meeting.start {
            let expected = audio.finalBeatOffset - meeting.start.timeIntervalSince(wallNow)
            let offset = min(expected + audio.outputLatency, audio.finalBeatOffset - Self.finalBeatTolerance)
            playback = audio.play(fromOffset: offset)
                ? Playback(meeting: meeting, isTest: current.isTest, audibleStartOffset: offset - audio.outputLatency)
                : nil
        } else if !audio.play(fromOffset: heardPosition) {
            playback = nil
        }
        evaluateAndPublish()
    }

    private func stopPlaybackOwned(byAnotherMeetingThan meetingID: Meeting.ID) -> Bool {
        guard let current = playback, current.meeting.id != meetingID else { return false }
        audio?.stop()
        playback = nil
        return true
    }

    private func stopCountdownThatMissedItsBeat(meetingID: Meeting.ID, clockNow: Date) -> Bool {
        guard let audio, audio.isPlaying, let current = playback, current.meeting.id == meetingID,
              let meeting = currentMeeting(of: current), meeting.start <= clockNow
        else { return false }
        let reachedFinalBeat = heardPosition(of: audio, since: current) + Self.finalBeatTolerance >= audio.finalBeatOffset
        guard !reachedFinalBeat else { return false }
        audio.stop()
        playback = nil
        return true
    }

    private func startPlayback(meetingID: Meeting.ID, audibleOffset: TimeInterval) {
        guard let meeting = meeting(withID: meetingID), let audio else {
            playback = nil
            return
        }
        let started = audio.play(fromOffset: audibleOffset + audio.outputLatency)
        playback = started
            ? Playback(meeting: meeting, isTest: testAlarm?.meeting.id == meetingID, audibleStartOffset: audibleOffset)
            : nil
    }

    private func mayRingOut(_ playback: Playback, wallNow: Date) -> Bool {
        guard let audio else { return false }
        let reachedFinalBeat = heardPosition(of: audio, since: playback) + Self.finalBeatTolerance >= audio.finalBeatOffset
        guard reachedFinalBeat else { return false }
        if playback.isTest { return true }
        guard let current = currentMeeting(of: playback), current.isQualifying,
              abs(current.start.timeIntervalSince(playback.meeting.start)) <= Self.audioClockTolerance
        else { return false }
        return settings.alarmSettings.allowsAlarm(for: current, at: wallNow)
    }

    private func resyncIfDrifted(meetingID: Meeting.ID, wallNow: Date) {
        guard let audio, audio.isPlaying, let current = playback, current.meeting.id == meetingID,
              let meeting = currentMeeting(of: current), wallNow < meeting.start
        else { return }
        let expected = audio.finalBeatOffset - meeting.start.timeIntervalSince(wallNow)
        let moved = meeting.start != current.meeting.start
        guard moved || abs(heardPosition(of: audio, since: current) - expected) > Self.audioClockTolerance
        else { return }
        playback = audio.play(fromOffset: expected + audio.outputLatency)
            ? Playback(meeting: meeting, isTest: current.isTest, audibleStartOffset: expected)
            : nil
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
