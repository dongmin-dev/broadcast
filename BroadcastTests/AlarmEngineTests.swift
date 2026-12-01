import BroadcastCore
import Foundation
import Testing
@testable import Broadcast

@MainActor
@Suite("Alarm engine")
struct AlarmEngineTests {
    let storage = TestDefaults()
    let audio = FakeAlarmAudio()
    let timer = FakeAlarmTimer()
    let clock = TestClock(TestDates.date(9, 0))
    let settings: SettingsStore
    let engine: AlarmEngine
    let start = TestDates.date(10, 0)

    init() {
        settings = storage.makeStore()
        let clock = clock
        engine = AlarmEngine(audio: audio, settings: settings, timer: timer, now: { clock.now },
                             calendar: { TestDates.calendar })
    }

    var standup: Meeting { makeMeeting("standup", "Standup", start: start) }

    func at(_ secondsBeforeStart: TimeInterval) {
        clock.now = start.addingTimeInterval(-secondsBeforeStart)
    }

    func advance(_ seconds: TimeInterval) {
        clock.advance(seconds)
        if audio.isPlaying { audio.audiblePosition += seconds }
        engine.evaluate()
    }

    var text: String? { engine.display.text }

    @Test func idleBeforeTheAlarmWindowAndWakesWhenItOpens() throws {
        at(200)
        engine.setMeetings([standup])
        #expect(engine.display == .idle)
        #expect(audio.plays.isEmpty)
        let delay = try #require(engine.scheduledDelay)
        #expect(abs(delay - (200 - audio.finalBeatOffset)) < 0.01)
    }

    @Test func startsTheTuneSoItsFinalBeatLandsOnTheStart() {
        at(audio.finalBeatOffset)
        engine.setMeetings([standup])
        #expect(audio.plays == [0])
        #expect(text == "Standup in 1:31")
        #expect(engine.display.flash == .none)
        #expect(engine.isPlaying)
    }

    @Test func aLateStartJoinsTheTuneWhereItWouldBe() throws {
        at(50)
        engine.setMeetings([standup])
        let offset = try #require(audio.plays.first)
        #expect(abs(offset - (audio.finalBeatOffset - 50)) < 0.001)
        #expect(text == "Standup in 0:50")
    }

    @Test func reEvaluatesEverySecondWhileCountingDown() throws {
        at(50)
        engine.setMeetings([standup])
        let delay = try #require(engine.scheduledDelay)
        #expect(delay > 0 && delay <= AlarmEngine.countdownRefreshInterval + AlarmEngine.tickSlack)
        clock.advance(1)
        audio.audiblePosition += 1
        timer.fire()
        #expect(text == "Standup in 0:49")
    }

    @Test func theCountdownFollowsTheAudioClock() {
        at(50)
        engine.setMeetings([standup])
        let outputLag = 0.3
        clock.advance(10)
        audio.audiblePosition += 10 - outputLag
        engine.evaluate()
        #expect(text == "Standup in 0:41")
    }

    @Test func theCountdownNeverShowsMoreThanItStartedWith() {
        at(50)
        engine.setMeetings([standup])
        audio.audiblePosition -= 0.25
        engine.evaluate()
        #expect(text == "Standup in 0:50")
    }

    @Test func flashesSlowFromEightAndFastFromThreeSeconds() {
        at(9)
        engine.setMeetings([standup])
        #expect(text == "Standup in 0:09")
        #expect(engine.display.flash == .none)
        advance(1)
        #expect(text == "Standup in 0:08")
        #expect(engine.display.flash == .slow)
        advance(4)
        #expect(text == "Standup in 0:04")
        #expect(engine.display.flash == .slow)
        advance(1)
        #expect(text == "Standup in 0:03")
        #expect(engine.display.flash == .fast)
    }

    @Test func goesLiveOnTheFinalBeatAndLetsTheTuneRingOut() {
        at(3)
        engine.setMeetings([standup])
        advance(3)
        #expect(text == "Standup is live!")
        #expect(engine.display.flash == .none)
        #expect(audio.stops == 0)
        #expect(audio.isPlaying)

        advance(audio.duration - audio.finalBeatOffset)
        audio.isPlaying = false
        engine.evaluate()
        #expect(audio.stops == 0)
        #expect(text == "Standup is live!")

        advance(AlarmPlanner.liveDuration)
        #expect(engine.display == .idle)
        #expect(audio.plays.count == 1)
    }

    @Test func backToBackMeetingsCountDownSilentlyWithoutRed() {
        let earlier = makeMeeting("design", "Design Review", start: start.addingTimeInterval(-1800), minutes: 30)
        let retro = makeMeeting("retro", "Retro", start: start)
        at(50)
        engine.setMeetings([earlier, retro])
        #expect(text == "Retro in 50 seconds...")
        #expect(engine.display.flash == .none)
        #expect(audio.plays.isEmpty)
        advance(45)
        #expect(text == "Retro in 5 seconds...")
        #expect(engine.display.flash == .none)
        #expect(audio.plays.isEmpty)
    }

    @Test func snoozedMeetingsProduceNothing() {
        at(200)
        engine.setMeetings([standup])
        engine.toggleSnooze(meetingID: standup.id)
        at(50)
        engine.evaluate()
        #expect(engine.display == .idle)
        #expect(audio.plays.isEmpty)
        at(0)
        engine.evaluate()
        #expect(engine.display == .idle)
    }

    @Test func snoozingDuringTheCountdownStopsEverything() {
        at(50)
        engine.setMeetings([standup])
        engine.toggleSnooze(meetingID: standup.id)
        #expect(audio.stops == 1)
        #expect(engine.display == .idle)
        #expect(engine.todayMeetings().first?.isSnoozed == true)
    }

    @Test func snoozesArePerOccurrence() {
        let today = makeMeeting("cal/standup_20261130", "Standup", start: start)
        let tomorrow = makeMeeting("cal/standup_20261201", "Standup", start: start.addingTimeInterval(86_400))
        at(200)
        engine.setMeetings([today, tomorrow])
        engine.toggleSnooze(meetingID: today.id)
        clock.now = tomorrow.start.addingTimeInterval(-50)
        engine.evaluate()
        #expect(text == "Standup in 0:50")
    }

    @Test func mutedForTodayIsAnExpiryAtMidnight() throws {
        at(200)
        engine.setMeetings([standup])
        engine.setMutedForRestOfToday(true)
        #expect(settings.alarmSettings.mutedThrough == TestDates.date(0, 0, day: 31))
        #expect(engine.indicator == .mutedToday)
        #expect(engine.display.indicator == .mutedToday)
        at(50)
        engine.evaluate()
        #expect(engine.display.text == nil)
        #expect(audio.plays.isEmpty)

        let tomorrow = makeMeeting("tomorrow", "Standup", start: start.addingTimeInterval(86_400))
        engine.setMeetings([standup, tomorrow])
        clock.now = tomorrow.start.addingTimeInterval(-50)
        engine.evaluate()
        #expect(!engine.isMutedForToday)
        #expect(engine.indicator == .normal)
        #expect(text == "Standup in 0:50")
        #expect(settings.alarmSettings.mutedThrough == nil)
    }

    @Test func mutingDuringTheCountdownStopsTheTune() {
        at(50)
        engine.setMeetings([standup])
        engine.setMutedForRestOfToday(true)
        #expect(audio.stops == 1)
        #expect(engine.display.text == nil)
        engine.setMutedForRestOfToday(false)
        #expect(text == "Standup in 0:50")
    }

    @Test func alarmsOffProducesNothing() {
        engine.setAlarmsEnabled(false)
        at(50)
        engine.setMeetings([standup])
        #expect(engine.display == StatusItemDisplay(indicator: .alarmsOff))
        #expect(audio.plays.isEmpty)
        engine.setAlarmsEnabled(true)
        #expect(text == "Standup in 0:50")
    }

    @Test func stopSoundStopsOnlyTheTune() {
        at(50)
        engine.setMeetings([standup])
        engine.stopSound()
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
        #expect(text == "Standup in 0:50")
        advance(1)
        advance(45)
        #expect(audio.plays.count == 1)
        #expect(text == "Standup in 0:04")
        #expect(engine.display.flash == .slow)
        advance(1)
        #expect(engine.display.flash == .fast)
        advance(3)
        #expect(text == "Standup is live!")
        advance(20)
        #expect(text == "Standup is live!")
        #expect(audio.plays.count == 1)
        #expect(!engine.isPlaying)
    }

    @Test func plannerStateAndSettingsArePersisted() {
        at(50)
        engine.setMeetings([standup])
        engine.toggleSnooze(meetingID: "other")
        let reloaded = storage.makeStore()
        #expect(reloaded.plannerState.decision(for: standup.id) == .sound)
        #expect(reloaded.alarmSettings.isSnoozed("other"))
    }

    @Test func aDriftingTuneIsMovedBackOnSchedule() throws {
        at(50)
        engine.setMeetings([standup])
        clock.advance(10)
        audio.audiblePosition += 4
        engine.evaluate()
        #expect(text == "Standup in 0:40")
        #expect(audio.plays.count == 2)
        let resynced = try #require(audio.plays.last)
        #expect(abs(resynced - (audio.finalBeatOffset - 40)) < 0.001)
    }

    @Test func todayListsOnlyTheRestOfToday() {
        let past = makeMeeting("past", start: TestDates.date(8, 0))
        let tomorrow = makeMeeting("tomorrow", start: TestDates.date(0, 30, day: 31))
        let noLink = makeMeeting("room", start: TestDates.date(11, 0), link: nil)
        engine.setMeetings([past, standup, tomorrow, noLink])
        #expect(engine.todayMeetings().map(\.id) == ["standup"])
    }

    @Test func aTestAlarmPlaysTheLastSecondsAndEndsWithTheTune() throws {
        engine.startTestAlarm()
        #expect(audio.plays == [audio.finalBeatOffset - AlarmEngine.testAlarmCountdown])
        #expect(text == "Test Alarm in 0:10")
        advance(AlarmEngine.testAlarmCountdown)
        #expect(text == "Test Alarm is live!")
        let test = try #require(engine.testAlarm)
        #expect(test.endsAt.timeIntervalSince(test.meeting.start) >= audio.duration - audio.finalBeatOffset)
        advance(test.endsAt.timeIntervalSince(clock.now))
        #expect(engine.testAlarm == nil)
        #expect(engine.display == .idle)
        #expect(audio.stops == 0)
    }

    @Test func aTestAlarmIgnoresAlarmsOff() {
        engine.setAlarmsEnabled(false)
        engine.startTestAlarm()
        #expect(text == "Test Alarm in 0:10")
        #expect(engine.display.indicator == .alarmsOff)
        #expect(engine.isPlaying)
    }

    @Test func stopSoundDuringATestAlarmKeepsTheCountdownFlashAndLive() throws {
        engine.startTestAlarm()
        advance(2)
        engine.stopSound()
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
        #expect(text == "Test Alarm in 0:08")
        #expect(engine.display.flash == .slow)
        advance(5)
        #expect(text == "Test Alarm in 0:03")
        #expect(engine.display.flash == .fast)
        advance(3)
        #expect(text == "Test Alarm is live!")
        #expect(engine.display.flash == .none)
        #expect(audio.plays.count == 1)
        let test = try #require(engine.testAlarm)
        advance(test.endsAt.timeIntervalSince(clock.now))
        #expect(engine.display == .idle)
        #expect(audio.plays.count == 1)
    }

    @Test func aRealAlarmTakesOverFromATestAlarm() throws {
        at(200)
        engine.startTestAlarm()
        at(50)
        engine.setMeetings([standup])
        #expect(engine.testAlarm == nil)
        #expect(text == "Standup in 0:50")
        let offset = try #require(audio.plays.last)
        #expect(abs(offset - (audio.finalBeatOffset - 50)) < 0.001)
    }

    #if DEBUG
    @Test func stopSoundAtEighteenSecondsKeepsTheDemoCountdown() {
        engine.runDemoAlarm()
        advance(2)
        #expect(text == "Standup in 0:18")
        engine.stopSound()
        #expect(text == "Standup in 0:18")
        #expect(!engine.isPlaying)
        advance(1)
        #expect(text == "Standup in 0:17")
        advance(17)
        #expect(text == "Standup is live!")
        #expect(audio.plays.count == 1)
    }

    @Test func theDemoCountdownIsCappedAtItsStartValue() {
        engine.runDemoAlarm()
        #expect(audio.plays == [audio.finalBeatOffset - AlarmEngine.demoCountdown])
        audio.audiblePosition -= 0.3
        engine.evaluate()
        #expect(text == "Standup in 0:20")
    }
    #endif

    @Test func outputLatencyIsAddedSoTheHeardBeatLandsOnTheStart() throws {
        audio.outputLatency = 0.25
        at(50)
        engine.setMeetings([standup])
        let offset = try #require(audio.plays.first)
        #expect(abs(offset - (audio.finalBeatOffset - 50 + 0.25)) < 0.001)
        #expect(abs(audio.audiblePosition - (audio.finalBeatOffset - 50)) < 0.001)
        #expect(text == "Standup in 0:50")
        advance(50)
        #expect(abs(audio.audiblePosition - audio.finalBeatOffset) < 0.001)
        #expect(text == "Standup is live!")
    }

    @Test func aFailedStartIsRetriedWhileTheCountdownRuns() throws {
        audio.playSucceeds = false
        at(50)
        engine.setMeetings([standup])
        #expect(audio.plays.count == 1)
        #expect(!engine.isPlaying)
        #expect(text == "Standup in 0:50")
        audio.playSucceeds = true
        advance(10)
        #expect(audio.plays.count == 2)
        #expect(engine.isPlaying)
        let retried = try #require(audio.plays.last)
        #expect(abs(retried - (audio.finalBeatOffset - 40)) < 0.001)
    }

    @Test func anInterruptedTuneIsRestartedAtTheCurrentOffset() throws {
        at(50)
        engine.setMeetings([standup])
        audio.isPlaying = false
        advance(5)
        #expect(audio.plays.count == 2)
        let resumed = try #require(audio.plays.last)
        #expect(abs(resumed - (audio.finalBeatOffset - 45)) < 0.001)
    }

    @Test func aFailedStartIsNotRetriedAfterTheMeetingStarts() {
        audio.playSucceeds = false
        at(1)
        engine.setMeetings([standup])
        audio.playSucceeds = true
        advance(2)
        #expect(audio.plays.count == 1)
        #expect(!engine.isPlaying)
    }

    @Test func aMeetingMovedIntoThePastStopsItsTune() {
        at(50)
        engine.setMeetings([standup])
        var moved = standup
        moved.start = start.addingTimeInterval(-3600)
        moved.end = moved.start.addingTimeInterval(600)
        engine.setMeetings([moved])
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
    }

    @Test func aMeetingMovedLaterStopsItsTuneUntilTheNewWindow() {
        at(50)
        engine.setMeetings([standup])
        var moved = standup
        moved.start = start.addingTimeInterval(3600)
        moved.end = moved.start.addingTimeInterval(1800)
        engine.setMeetings([moved])
        #expect(audio.stops == 1)
        #expect(engine.display.text == nil)
    }

    @Test func aMeetingMovedByAMinuteIsReSeeked() throws {
        at(50)
        engine.setMeetings([standup])
        var moved = standup
        moved.start = start.addingTimeInterval(20)
        moved.end = moved.end.addingTimeInterval(20)
        engine.setMeetings([moved])
        #expect(audio.stops == 0)
        let reseeked = try #require(audio.plays.last)
        #expect(abs(reseeked - (audio.finalBeatOffset - 70)) < 0.001)
        #expect(text == "Standup in 1:10")
    }

    @Test func snoozingDuringTheRingOutStopsTheTune() {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        #expect(text == "Standup is live!")
        engine.toggleSnooze(meetingID: standup.id)
        #expect(audio.stops == 1)
    }

    @Test func publishesChanges() {
        var changes = 0
        engine.onChange = { changes += 1 }
        at(50)
        engine.setMeetings([standup])
        #expect(changes == 1)
        engine.evaluate()
        #expect(changes == 1)
        engine.setAlarmsEnabled(false)
        #expect(changes >= 2)
    }

    @Test func worksWithoutAudio() {
        let silent = AlarmEngine(audio: nil, settings: settings, timer: FakeAlarmTimer(), now: { [clock] in clock.now })
        at(-1)
        silent.setMeetings([standup])
        #expect(silent.display.text == "Standup is live!")
    }

    @Test func flashMapping() {
        #expect(StatusItemDisplay.Flash(FlashStyle.none) == .none)
        #expect(StatusItemDisplay.Flash(FlashStyle.slow) == .slow)
        #expect(StatusItemDisplay.Flash(FlashStyle.fast) == .fast)
    }

    @Test func aMeetingMovedTwoSecondsLaterIsReTimed() throws {
        at(50)
        engine.setMeetings([standup])
        advance(10)
        var moved = standup
        moved.start = start.addingTimeInterval(2)
        moved.end = moved.end.addingTimeInterval(2)
        engine.setMeetings([moved])
        #expect(audio.plays.count == 2)
        let retimed = try #require(audio.plays.last)
        #expect(abs(retimed - (audio.finalBeatOffset - 42)) < 0.001)
        #expect(text == "Standup in 0:42")
        advance(42)
        #expect(text == "Standup is live!")
        #expect(abs(audio.audiblePosition - audio.finalBeatOffset) < 0.001)
    }

    @Test func aRemovedMeetingsTuneStopsWhenAnotherMeetingIsRingingOut() {
        at(50)
        engine.setMeetings([standup])
        #expect(engine.isPlaying)
        let retro = makeMeeting("retro", "Retro", start: clock.now.addingTimeInterval(-2))
        engine.setMeetings([retro])
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
        #expect(text == "Retro is live!")
    }

    @Test func aMeetingDeclinedDuringItsRingOutStopsTheTune() {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        #expect(text == "Standup is live!")
        #expect(engine.isPlaying)
        var declined = standup
        declined.isDeclinedBySelf = true
        engine.setMeetings([declined])
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
    }

    @Test func aMeetingMovedIntoItsRingOutWindowStopsTheCountdownTune() {
        at(50)
        engine.setMeetings([standup])
        var moved = standup
        moved.start = clock.now.addingTimeInterval(-2)
        moved.end = moved.start.addingTimeInterval(1800)
        engine.setMeetings([moved])
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
        advance(1)
        #expect(audio.plays.count == 1)
    }

    @Test func anOutputChangeMidCountdownResumesFromTheDeadlineWithTheNewLatency() throws {
        at(50)
        engine.setMeetings([standup])
        advance(10)
        audio.audiblePosition -= 0.2
        audio.changeOutput(latency: 0.3)
        let resumed = try #require(audio.plays.last)
        #expect(audio.plays.count == 2)
        #expect(abs(resumed - (audio.finalBeatOffset - 40 + 0.3)) < 0.001)
        #expect(abs(audio.audiblePosition - (audio.finalBeatOffset - 40)) < 0.001)
        advance(40)
        #expect(abs(audio.audiblePosition - audio.finalBeatOffset) < 0.001)
        #expect(text == "Standup is live!")
        #expect(audio.stops == 0)
    }

    @Test func anOutputChangeDuringTheRingOutCarriesOnFromWhatWasHeard() throws {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        let heard = audio.audiblePosition
        audio.changeOutput(latency: 0.3)
        let resumed = try #require(audio.plays.last)
        #expect(abs(resumed - heard) < 0.001)
        #expect(engine.isPlaying)
        #expect(text == "Standup is live!")
    }

    @Test func alarmsOffStopsARingOutAfterTheClockJumpsAhead() {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        clock.setWallClock(clock.now.addingTimeInterval(600))
        engine.evaluate()
        #expect(engine.isPlaying)
        #expect(audio.stops == 0)
        engine.setAlarmsEnabled(false)
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
    }

    @Test func snoozingStopsARingOutAfterTheClockJumpsAhead() {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        clock.setWallClock(clock.now.addingTimeInterval(600))
        engine.evaluate()
        #expect(engine.isPlaying)
        engine.toggleSnooze(meetingID: standup.id)
        #expect(audio.stops == 1)
        #expect(!engine.isPlaying)
    }

    @Test func theRingOutRecordIsDroppedOnceTheTuneEnds() {
        at(1)
        engine.setMeetings([standup])
        advance(2)
        clock.setWallClock(clock.now.addingTimeInterval(600))
        engine.evaluate()
        audio.isPlaying = false
        engine.evaluate()
        engine.setAlarmsEnabled(false)
        #expect(audio.stops == 0)
    }

    @Test func anOutputChangeAfterTheFinalBeatWasHeardKeepsTheRingOut() throws {
        at(1)
        engine.setMeetings([standup])
        audio.audiblePosition = audio.finalBeatOffset + 0.5
        clock.now = start.addingTimeInterval(-0.5)
        engine.evaluate()
        #expect(text == "Standup is live!")
        let heard = audio.audiblePosition
        audio.changeOutput(latency: 0.3)
        let resumed = try #require(audio.plays.last)
        #expect(abs(resumed - heard) < 0.001)
        #expect(text == "Standup is live!")
        #expect(engine.isPlaying)
    }

    @Test func anOutputTooSlowForTheDeadlineStillPlaysTheFinalBeatLate() throws {
        at(1)
        engine.setMeetings([standup])
        advance(0.8)
        audio.changeOutput(latency: 0.5)
        let resumed = try #require(audio.plays.last)
        #expect(resumed < audio.finalBeatOffset)
        #expect(abs(resumed - (audio.finalBeatOffset - AlarmEngine.finalBeatTolerance)) < 0.001)

        advance(0.2)
        #expect(audio.stops == 0)
        #expect(text?.hasSuffix("0:01") == true)
        advance(0.4)
        #expect(audio.audiblePosition >= audio.finalBeatOffset)
        #expect(text == "Standup is live!")
        #expect(audio.stops == 0)
        #expect(audio.plays.count == 2)
    }

    @Test func aRingOutShorterThanTheNewLatencyStillFinishes() throws {
        at(1)
        engine.setMeetings([standup])
        advance(1 + audio.duration - audio.finalBeatOffset - 0.1)
        let heard = audio.audiblePosition
        audio.changeOutput(latency: 0.5)
        #expect(try #require(audio.plays.last) == heard)
        #expect(engine.isPlaying)
    }
}
