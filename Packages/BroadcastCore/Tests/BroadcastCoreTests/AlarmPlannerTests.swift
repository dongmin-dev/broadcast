import Foundation
import Testing
@testable import BroadcastCore

private let beat: TimeInterval = 90.5
private let duration: TimeInterval = 95.04
private let tail = duration - beat
private let base = Date(timeIntervalSinceReferenceDate: 800_000_000)
private let link = URL(string: "https://meet.google.com/abc-defg-hij")!

private func mtg(_ id: String, _ title: String? = nil, at startOffset: TimeInterval,
                 minutes: Double = 30, link: URL? = link,
                 allDay: Bool = false, cancelled: Bool = false, declined: Bool = false) -> Meeting {
    Meeting(id: id, title: title ?? id, start: base.addingTimeInterval(startOffset),
            end: base.addingTimeInterval(startOffset + minutes * 60),
            isAllDay: allDay, isCancelled: cancelled, isDeclinedBySelf: declined, conferenceURL: link)
}

private func at(_ seconds: TimeInterval) -> Date { base.addingTimeInterval(seconds) }

private func plan(_ meetings: [Meeting], _ now: TimeInterval, playing: String? = nil,
                  playingTune: AlarmTune? = nil,
                  settings: AlarmSettings = AlarmSettings(),
                  state: AlarmPlannerState = AlarmPlannerState()) -> AlarmPresentation {
    AlarmPlanner.presentation(meetings: meetings, now: at(now), beatOffset: beat, duration: duration,
                              settings: settings, state: state, playingMeetingID: playing, playingTune: playingTune)
}

private func userVisibleFields(_ p: AlarmPresentation) -> [String] {
    [p.text ?? "-", "\(p.flash)", "\(p.audio)", p.nextMeeting?.id ?? "-", "\(String(describing: p.nextWakeDate))"]
}

@Suite struct IdleTests {
    @Test func noMeetings() {
        let p = plan([], 0)
        #expect(p == AlarmPresentation())
        #expect(p.isIdle)
    }

    @Test func idleBeforeWindowShowsNextMeetingAndWakesAtWindowStart() {
        let standup = mtg("standup", at: 3600)
        let p = plan([standup], 0)
        #expect(p.text == nil)
        #expect(p.flash == .none)
        #expect(p.audio == .none)
        #expect(p.nextMeeting == standup)
        #expect(p.nextWakeDate == at(3600 - beat))
    }

    @Test func nextMeetingIsEarliestUpcomingQualifying() {
        let later = mtg("later", at: 7200)
        let sooner = mtg("sooner", at: 3600)
        let noLink = mtg("nolink", at: 1800, link: nil)
        let cancelled = mtg("cancelled", at: 900, cancelled: true)
        #expect(plan([later, noLink, sooner, cancelled], 0).nextMeeting == sooner)
    }

    @Test func nonQualifyingMeetingsNeverAlarm() {
        let ms = [
            mtg("a", at: 10, link: nil),
            mtg("b", at: 10, allDay: true),
            mtg("c", at: 10, cancelled: true),
            mtg("d", at: 10, declined: true),
        ]
        let p = plan(ms, 0)
        #expect(p.isIdle)
        #expect(p.audio == .none)
        #expect(p.nextMeeting == nil)
        #expect(p.nextWakeDate == nil)
    }

    @Test func backToIdleAfterLivePeriod() {
        let p = plan([mtg("standup", at: 0)], AlarmPlanner.liveDuration)
        #expect(p.isIdle)
        #expect(p.audio == .none)
        #expect(p.nextMeeting == nil)
        #expect(p.nextWakeDate == nil)
    }

    @Test func zeroBeatOffsetNeverAlarmsButShowsLive() {
        let m = mtg("standup", at: 10)
        let p = AlarmPlanner.presentation(meetings: [m], now: base, beatOffset: 0, duration: duration)
        #expect(p.isIdle)
        #expect(p.nextWakeDate == at(10))
        let q = AlarmPlanner.presentation(meetings: [m], now: at(11), beatOffset: 0, duration: duration)
        #expect(q.text == "standup is live!")
        #expect(q.audio == .none)
    }
}

@Suite struct NormalAlarmTests {
    let standup = mtg("standup", "Standup", at: 0)

    @Test func windowIsBeatOffsetLong() {
        let p = plan([standup], -beat)
        #expect(p.audio == .play(offset: 0, meetingID: "standup"))
        #expect(p.text == "Standup in 1:31")
        #expect(AlarmPlanner.countdownSeconds(90.5) == 91)
        #expect(p.flash == .none)
        #expect(p.focusedMeetingID == "standup")
        #expect(p.nextMeeting == standup)
        let before = plan([standup], -beat - 0.01)
        #expect(before.isIdle)
        #expect(before.audio == .none)
        #expect(before.nextWakeDate == at(-beat))
    }

    @Test func textExample() {
        #expect(plan([standup], -16).text == "Standup in 0:16")
        #expect(plan([standup], -15.5).text == "Standup in 0:16")
        #expect(plan([standup], -75).text == "Standup in 1:15")
    }

    @Test func lateEntryOffsetPutsFinalBeatOnStart() {
        let p = plan([standup], -40)
        guard case let .play(offset, id) = p.audio else {
            Issue.record("expected play, got \(p.audio)"); return
        }
        #expect(id == "standup")
        let remaining: TimeInterval = 40
        #expect(abs(offset + remaining - beat) < 1e-9)
    }

    @Test func keepPlayingWhenAlreadyPlayingThatMeeting() {
        #expect(plan([standup], -40, playing: "standup").audio == .keepPlaying(meetingID: "standup"))
        #expect(plan([standup], -40, playing: "other").audio == .play(offset: beat - 40, meetingID: "standup"))
    }

    @Test func tuneRingsOutAfterStartAndIsNeverStartedThere() {
        for t in [0.0, 1, tail - 0.01] {
            #expect(plan([standup], t).audio == .keepPlaying(meetingID: "standup"))
            #expect(plan([standup], t, playing: "standup").audio == .keepPlaying(meetingID: "standup"))
        }
        #expect(plan([standup], tail).audio == .none)
        #expect(plan([standup], 20).audio == .none)
        let appLaunchedLateTimes = stride(from: 0.0, through: 40, by: 0.25)
        for t in appLaunchedLateTimes {
            if case .play = plan([standup], t).audio { Issue.record("play after start at \(t)") }
        }
    }

    @Test func wakesEverySecondAndAtEndOfTail() {
        #expect(plan([standup], -16).nextWakeDate == at(-15))
        #expect(plan([standup], -15.5).nextWakeDate == at(-15))
        #expect(plan([standup], -0.2).nextWakeDate == at(0))
        #expect(plan([standup], -beat).nextWakeDate == at(-90))
        #expect(plan([standup], 0).nextWakeDate == at(tail))
        #expect(plan([standup], tail).nextWakeDate == at(30))
    }

    @Test func countdownTicksThroughWholeWindow() {
        var now = at(-beat)
        var shown: [String] = []
        var state = AlarmPlannerState()
        while now < at(0) {
            let p = AlarmPlanner.presentation(meetings: [standup], now: now, beatOffset: beat,
                                              duration: duration, state: state)
            shown.append(p.text!)
            state = p.state
            now = p.nextWakeDate!
        }
        #expect(shown.count == 91)
        #expect(shown.first == "Standup in 1:31")
        #expect(shown.last == "Standup in 0:01")
        #expect(Set(shown).count == shown.count)
    }
}

@Suite struct FlashTests {
    let m = mtg("m", "Standup", at: 0)

    @Test func thresholds() {
        #expect(AlarmPlanner.slowFlashThreshold == 8)
        #expect(AlarmPlanner.fastFlashThreshold == 3)
    }

    @Test(arguments: [
        (-9.0, FlashStyle.none), (-8.01, .none), (-8.0, .slow), (-5.0, .slow),
        (-3.01, .slow), (-3.0, .fast), (-0.5, .fast),
    ])
    func flashByRemaining(now: TimeInterval, expected: FlashStyle) {
        #expect(plan([m], now).flash == expected)
    }
}

@Suite struct LiveTests {
    let m = mtg("m", "Standup", at: 0)

    @Test func liveForThirtySecondsWithNormalLook() {
        #expect(AlarmPlanner.liveDuration == 30)
        for t in [0.0, 1, 4.6, 15, 29.9] {
            let p = plan([m], t)
            #expect(p.text == "Standup is live!")
            #expect(p.flash == .none)
        }
        #expect(plan([m], 30).isIdle)
        #expect(plan([m], 30).audio == .none)
    }

    @Test func nextMeetingDuringLiveIsTheFollowingOne() {
        let next = mtg("next", at: 3600)
        #expect(plan([m, next], 5).nextMeeting == next)
    }

    @Test func liveEvenIfAppMissedTheAlarm() {
        #expect(plan([m], 10).text == "Standup is live!")
    }
}

@Suite struct BackToBackTests {
    @Test func windowBeginsWhileAnotherMeetingInProgress() {
        let first = mtg("first", "Planning", at: 0, minutes: 30)
        let second = mtg("second", "Review", at: 1800)
        let p = plan([first, second], 1800 - 40)
        #expect(p.text == "Review in 40 seconds...")
        #expect(p.audio == .none)
        #expect(p.flash == .none)
        #expect(p.focusedMeetingID == "second")
        let q = plan([first, second], 1800 - 2)
        #expect(q.flash == .none)
        #expect(q.audio == .none)
        #expect(q.text == "Review in 2 seconds...")
        #expect(plan([first, second], 1800 - 0.5).text == "Review in 1 second...")
        let live = plan([first, second], 1800)
        #expect(live.text == "Review is live!")
        let silentMeetingHasNoTail = live.audio == .none
        #expect(silentMeetingHasNoTail)
    }

    @Test func staysSilentEvenAfterOverlappingMeetingEnds() {
        let first = mtg("first", at: 0, minutes: 1)
        let second = mtg("second", at: 60 + beat - 10)
        #expect(first.end == at(60))
        let p = plan([first, second], 61)
        #expect(p.audio == .none)
        #expect(p.text?.hasSuffix("seconds...") == true)
    }

    @Test func windowBeginsWhileAnotherAlarmPlays() {
        let a = mtg("a", "Alpha", at: 0)
        let b = mtg("b", "Beta", at: 20)
        let p = plan([a, b], -10)
        #expect(p.audio == .play(offset: beat - 10, meetingID: "a"))
        #expect(p.text == "Alpha in 0:10")
        #expect(plan([a, b], -5).flash == .slow)
        #expect(plan([a, b], -5, playing: "a").audio == .keepPlaying(meetingID: "a"))
        let q = plan([a, b], 2)
        #expect(q.text == "Beta in 18 seconds...")
        #expect(q.audio == .keepPlaying(meetingID: "a"))
        #expect(q.flash == .none)
        #expect(plan([a, b], 20).text == "Beta is live!")
        #expect(plan([a, b], 20).audio == .none)
    }

    @Test func windowBeginningDuringTailIsSilent() {
        let a = mtg("a", at: 0, minutes: 1.0 / 60)
        let b = mtg("b", at: 2 + beat)
        let bWindowStart = b.start.addingTimeInterval(-beat)
        #expect(!a.isInProgress(at: bWindowStart))
        #expect(bWindowStart < a.start.addingTimeInterval(tail))
        #expect(AlarmPlanner.decide(AlarmPlanner.sortedQualifying([a, b]), beat: beat, tail: tail,
                                    settings: AlarmSettings(), state: AlarmPlannerState()) == [.sound, .silent])
        let c = mtg("c", at: tail + 0.5 + beat)
        #expect(AlarmPlanner.decide(AlarmPlanner.sortedQualifying([a, c]), beat: beat, tail: tail,
                                    settings: AlarmSettings(), state: AlarmPlannerState()) == [.sound, .sound])
    }

    @Test func sameStartOnlyOneTune() {
        let a = mtg("a", at: 0)
        let b = mtg("b", at: 0)
        let p = plan([b, a], -30)
        #expect(p.audio.meetingID == "a")
        #expect(p.text == "a in 0:30")
    }

    @Test func backToBackChainOnlyFirstPlays() {
        let ms = [mtg("a", at: 0), mtg("b", at: 30), mtg("c", at: 60)]
        let decisions = AlarmPlanner.decide(ms, beat: beat, tail: tail, settings: AlarmSettings(), state: AlarmPlannerState())
        #expect(decisions == [.sound, .silent, .silent])
        #expect(plan(ms, -1).audio.meetingID == "a")
        #expect(plan(ms, 10).text == "b in 20 seconds...")
        #expect(plan(ms, 40).text == "c in 20 seconds...")
        #expect(plan(ms, 40).audio == .none)
    }

    @Test func meetingAfterGapPlaysNormally() {
        let a = mtg("a", at: 0, minutes: 30)
        let b = mtg("b", "Beta", at: 3600)
        let p = plan([a, b], 3600 - 10)
        #expect(p.audio == .play(offset: beat - 10, meetingID: "b"))
        #expect(p.text == "Beta in 0:10")
    }

    @Test func nonQualifyingInProgressMeetingDoesNotSuppress() {
        let busy = mtg("busy", at: 0, minutes: 60, link: nil)
        let b = mtg("b", at: 1800)
        #expect(plan([busy, b], 1800 - 10).audio == .play(offset: beat - 10, meetingID: "b"))
    }

    @Test func countdownWakesEachSecond() {
        let first = mtg("first", at: 0, minutes: 30)
        let second = mtg("second", at: 1800)
        #expect(plan([first, second], 1800 - 40.4).nextWakeDate == at(1800 - 40))
    }

    @Test func fiveThousandMeetingsStayCheap() {
        let ms = (0..<5000).map { mtg("m\($0)", at: Double($0) * 3600, minutes: 30) }
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = plan(ms, 2500 * 3600 - 10) }
        #expect(plan(ms, 2500 * 3600 - 10).audio == .play(offset: beat - 10, meetingID: "m2500"))
        #expect(elapsed < .seconds(1))
    }
}

@Suite struct PlannerStateTests {
    @Test func silentCountdownSurvivesRefreshThatDropsEarlierMeeting() {
        let first = mtg("first", at: 0, minutes: 1)
        let second = mtg("second", at: 60 + beat - 10)
        #expect(first.isInProgress(at: second.start.addingTimeInterval(-beat)))
        let p1 = plan([first, second], 55)
        #expect(p1.audio == .none)
        #expect(p1.state.decision(for: "second") == .silent)
        let refreshedAfterFirstEnded = [second]
        let p2 = plan(refreshedAfterFirstEnded, 61, state: p1.state)
        #expect(p2.audio == .none)
        #expect(p2.flash == .none)
        #expect(p2.text?.hasSuffix("seconds...") == true)
        if case .play = plan(refreshedAfterFirstEnded, 61).audio {} else { Issue.record("expected recompute to play") }
    }

    @Test func soundingAlarmSurvivesNewOverlappingMeeting() {
        let a = mtg("a", at: 0)
        let p1 = plan([a], -50)
        #expect(p1.state.decision(for: "a") == .sound)
        let intruder = mtg("intruder", at: -600, minutes: 60)
        let p2 = plan([intruder, a], -40, playing: "a", state: p1.state)
        #expect(p2.audio == .keepPlaying(meetingID: "a"))
        #expect(p2.text == "a in 0:40")
    }

    @Test func entriesExpireAndRescheduleDecidesAnew() {
        let a = mtg("a", at: 0)
        let s = plan([a], -50).state
        #expect(plan([a], tail, state: s).state.decision(for: "a") == nil)
        let moved = mtg("a", at: 3600)
        #expect(AlarmPlanner.decide([moved], beat: beat, tail: tail, settings: AlarmSettings(), state: s) == [.sound])
    }

    @Test func activeOwnerKeepsSoundWhenRefreshAddsEarlierMeetingWithOpenWindow() {
        let b = mtg("b", "Beta", at: 0)
        let p1 = plan([b], -50)
        #expect(p1.audio == .play(offset: beat - 50, meetingID: "b"))
        let newcomer = mtg("a", "Alpha", at: -30)
        #expect(newcomer.start.addingTimeInterval(-beat) <= at(-40))
        let p2 = plan([newcomer, b], -40, playingTune: AlarmTune(b), state: p1.state)
        #expect(p2.audio == .keepPlaying(meetingID: "b"))
        #expect(p2.audioTune == AlarmTune(b))
        #expect(p2.text == "Beta in 0:40")
        #expect(p2.state.decision(for: "a") == .silent)
        let p3 = plan([newcomer, b], -20, playingTune: AlarmTune(b), state: p2.state)
        #expect(p3.audio == .keepPlaying(meetingID: "b"))
        #expect(plan([newcomer, b], -40).audio.meetingID == "a")
    }

    @Test func snoozedActiveOwnerLosesSoundToNewcomer() {
        let b = mtg("b", at: 0)
        let p1 = plan([b], -50)
        let newcomer = mtg("a", at: -30)
        let p2 = plan([newcomer, b], -40, playingTune: AlarmTune(b),
                      settings: AlarmSettings(snoozedMeetingIDs: ["b"]), state: p1.state)
        #expect(p2.audio == .play(offset: beat - 10, meetingID: "a"))
    }

    @Test func silentDecisionOutlivesStartWhileItsRingOutCouldAffectAnotherAlarm() {
        let first = mtg("first", at: 0, minutes: 1)
        let second = mtg("second", at: 60 + beat - 10, minutes: 1.0 / 60)
        let thirdMoved = Meeting(id: "third", title: "Third", start: second.start.addingTimeInterval(2 + beat),
                                 end: second.start.addingTimeInterval(3600), conferenceURL: link)
        #expect(second.end < thirdMoved.start.addingTimeInterval(-beat))
        let secondStart = second.start.timeIntervalSince(base)
        let p1 = plan([first, second, thirdMoved], 55)
        #expect(p1.state.decision(for: "second") == .silent)
        let refreshedAfterFirstEnded = [second, thirdMoved]
        let p2 = plan(refreshedAfterFirstEnded, secondStart + 1, state: p1.state)
        #expect(p2.audio == .none)
        #expect(p2.state.decision(for: "second") == .silent)
        let p3 = plan(refreshedAfterFirstEnded, secondStart + 3, state: p2.state)
        #expect(p3.audio == .play(offset: 1, meetingID: "third"))
        #expect(plan(refreshedAfterFirstEnded, secondStart + 3).audio == .keepPlaying(meetingID: "second"))
    }

    @Test func movedStartRealignsPlayingTune() {
        let original = mtg("a", at: 0)
        let p1 = plan([original], -50)
        let moved = mtg("a", at: 10)
        let p2 = plan([moved], -40, playingTune: AlarmTune(original), state: p1.state)
        #expect(p2.audio == .play(offset: beat - 50, meetingID: "a"))
        #expect(p2.audioTune == AlarmTune(moved))
        let p3 = plan([moved], -39, playingTune: AlarmTune(moved), state: p2.state)
        #expect(p3.audio == .keepPlaying(meetingID: "a"))
        #expect(plan([moved], -40, playing: "a").audio == .keepPlaying(meetingID: "a"))
    }

    @Test func ringOutOfMovedMeetingIsNotKeptForOldTune() {
        let original = mtg("a", at: 0)
        let p1 = plan([original], -50)
        let moved = mtg("a", at: -45)
        let p2 = plan([moved], -44, playingTune: AlarmTune(original), state: p1.state)
        #expect(p2.audio == .none)
        #expect(plan([moved], -44, playingTune: AlarmTune(moved), state: p1.state).audio == .keepPlaying(meetingID: "a"))
        #expect(plan([moved], -44, state: p1.state).audio == .keepPlaying(meetingID: "a"))
    }

    @Test func muteEndingExactlyAtStartKeepsThatTuneFromCounting() {
        let a = mtg("a", at: 0)
        let b = mtg("b", "Beta", at: 20)
        let muted = AlarmSettings(mutedThrough: at(0))
        let p1 = plan([a, b], -100, settings: muted)
        #expect(p1.nextWakeDate == at(0))
        let p2 = plan([a, b], 0, settings: muted, state: p1.state)
        #expect(p2.audio == .play(offset: beat - 20, meetingID: "b"))
        #expect(p2.text == "Beta in 0:20")
        let p3 = plan([a, b], 0.01, settings: muted, state: p1.state)
        #expect(p3.audio.meetingID == "b")
    }

    @Test func tuneMutedThroughItsStartDoesNotSilenceNextAlarmAfterMuteEnds() {
        let a = mtg("a", at: 0)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(10)))
        #expect(p1.audio == .none)
        let p2 = plan([a, b], 10, state: p1.state)
        #expect(p2.audio == .play(offset: beat - 10, meetingID: "b"))
        #expect(p2.text == "Beta in 0:10")
        let withoutMemory = plan([a, b], 10)
        #expect(withoutMemory.audio == .none)
        #expect(withoutMemory.text == "Beta in 10 seconds...")
    }

    @Test func tuneDisabledThroughItsStartDoesNotCountAfterReenabling() {
        let a = mtg("a", at: 0)
        let b = mtg("b", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(alarmsEnabled: false))
        let p2 = plan([a, b], 2, state: p1.state)
        #expect(p2.audio == .play(offset: beat - 18, meetingID: "b"))
        let reenabledBeforeStart = plan([a, b], -40, state: p1.state)
        #expect(reenabledBeforeStart.audio == .play(offset: beat - 40, meetingID: "a"))
    }

    @Test func tuneStoppedByMuteBeforeStartDoesNotOwnRingOutAfterUnmute() {
        let a = mtg("a", at: 0)
        let p1 = plan([a], -50)
        let p2 = plan([a], -5, playingTune: AlarmTune(a), settings: AlarmSettings(mutedThrough: at(60)),
                      state: p1.state)
        #expect(p2.audio == .none)
        let p3 = plan([a], 1, state: p2.state)
        #expect(p3.audio == .none)
        #expect(p3.text == "a is live!")
        #expect(plan([a], 1, state: p1.state).audio == .keepPlaying(meetingID: "a"))
    }

    @Test func tuneSnoozedThroughItsStartDoesNotCountAfterUnsnooze() {
        let a = mtg("a", at: 0)
        let b = mtg("b", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(snoozedMeetingIDs: ["a"]))
        let p2 = plan([a, b], 2, state: p1.state)
        #expect(p2.audio == .play(offset: beat - 18, meetingID: "b"))
        let unsnoozedBeforeStart = plan([a, b], -40, state: p1.state)
        #expect(unsnoozedBeforeStart.audio == .play(offset: beat - 40, meetingID: "a"))
        #expect(plan([a, b], 2, state: unsnoozedBeforeStart.state).audio == .keepPlaying(meetingID: "a"))
    }

    @Test(arguments: [AlarmSettings(), AlarmSettings(mutedThrough: at(0))])
    func lateWakeAfterTimedMuteKeepsDeadlineButMissedCountdownDoesNotSilenceNextAlarm(afterExpiry: AlarmSettings) {
        let a = mtg("a", "Alpha", at: 1)
        let b = mtg("b", "Beta", at: 60)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        #expect(p1.nextWakeDate == at(0))
        let onTime = plan([a, b], 0, settings: afterExpiry, state: p1.state)
        #expect(onTime.audio == .play(offset: beat - 1, meetingID: "a"))
        let late = plan([a, b], 2, settings: afterExpiry, state: p1.state)
        #expect(late.state.allAlarmsBlocked.map(\.to) == [at(0)])
        #expect(late.state.decision(for: "a") == .silent)
        #expect(late.state.decision(for: "b") == .sound)
        #expect(late.audio == .play(offset: beat - 58, meetingID: "b"))
        #expect(late.text == "Beta in 0:58")
        let next = plan([a, b], 10, settings: afterExpiry, state: late.state)
        #expect(next.audio == .play(offset: beat - 50, meetingID: "b"))
        #expect(next.text == "Beta in 0:50")
    }

    @Test func lateWakeMatchesStatelessPlannerAfterMissedCountdown() {
        let a = mtg("a", "Alpha", at: 1)
        let b = mtg("b", "Beta", at: 60)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let observedUnmuteAtWake = plan([a, b], 2, settings: AlarmSettings(mutedThrough: at(2)), state: p1.state)
        let late = plan([a, b], 2, state: p1.state)
        #expect(userVisibleFields(late) == userVisibleFields(observedUnmuteAtWake))
    }

    @Test func countdownObservedAfterDeadlineStillOwnsRingOut() {
        let a = mtg("a", "Alpha", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let p2 = plan([a, b], 0.5, state: p1.state)
        #expect(p2.audio == .play(offset: beat - 0.5, meetingID: "a"))
        let p3 = plan([a, b], 2, playingTune: AlarmTune(a), state: p2.state)
        #expect(p3.audio == .keepPlaying(meetingID: "a"))
        #expect(p3.text == "Beta in 18 seconds...")
    }

    @Test func muteRenewedAfterUnobservedExpiryStartsANewBlockedPeriod() {
        let a = mtg("a", "Alpha", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let p2 = plan([a, b], 5, settings: AlarmSettings(mutedThrough: at(3600)), state: p1.state)
        #expect(p2.audio == .none)
        #expect(p2.text == nil)
        #expect(p2.state.allAlarmsBlocked.map(\.from) == [at(-100), at(5)])
        #expect(p2.state.allAlarmsBlocked.map(\.to) == [at(0), nil])
        let p3 = plan([a, b], 10, state: p2.state)
        #expect(p3.audio == .play(offset: beat - 10, meetingID: "b"))
    }

    @Test func manualUnmuteBeforeDeadlineClosesMuteWhenObserved() {
        let a = mtg("a", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(3600)))
        let p2 = plan([a, b], 2, state: p1.state)
        #expect(p2.state.allAlarmsBlocked.map(\.to) == [at(2)])
        #expect(p2.audio == .play(offset: beat - 18, meetingID: "b"))
        #expect(p2.text == "Beta in 0:18")
    }

    @Test func reenablingAfterMuteDeadlineClosesBlockWhenObserved() {
        let a = mtg("a", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(alarmsEnabled: false, mutedThrough: at(0)))
        let p2 = plan([a, b], 2, settings: AlarmSettings(mutedThrough: at(0)), state: p1.state)
        #expect(p2.state.allAlarmsBlocked.map(\.to) == [at(2)])
        #expect(p2.audio == .play(offset: beat - 18, meetingID: "b"))
    }

    @Test func reenablingWhileMutedLetsMuteExpireAtItsDeadline() {
        let a = mtg("a", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(alarmsEnabled: false, mutedThrough: at(0)))
        let p2 = plan([a, b], -50, settings: AlarmSettings(mutedThrough: at(0)), state: p1.state)
        let p3 = plan([a, b], 2, state: p2.state)
        #expect(p3.state.allAlarmsBlocked.map(\.to) == [at(0)])
        #expect(p3.audio == .play(offset: beat - 18, meetingID: "b"))
    }

    @Test func disablingAfterUnobservedMuteExpiryDoesNotReachBackToDeadline() {
        let a = mtg("a", at: 1)
        let b = mtg("b", "Beta", at: 20)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let p2 = plan([a, b], 5, settings: AlarmSettings(alarmsEnabled: false), state: p1.state)
        #expect(p2.state.allAlarmsBlocked.map(\.from) == [at(-100), at(5)])
        #expect(p2.state.allAlarmsBlocked.map(\.to) == [at(0), nil])
    }

    @Test func lateWakePastMutedTuneRingOutStillLetsNextAlarmSound() {
        let a = mtg("a", at: 0, minutes: 0.04)
        let b = mtg("b", "Beta", at: 93)
        let p1 = plan([a, b], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let p2 = plan([a, b], 1, state: p1.state)
        #expect(p2.audio == .none)
        let onTime = plan([a, b], 3, state: p2.state)
        #expect(onTime.audio == .play(offset: beat - 90, meetingID: "b"))
        let late = plan([a, b], 10, state: p2.state)
        #expect(late.audio == .play(offset: beat - 83, meetingID: "b"))
        #expect(late.text == "Beta in 1:23")
    }

    @Test func lateWakePastSnoozedTuneRingOutStillLetsNextAlarmSound() {
        let a = mtg("a", at: 0, minutes: 0.04)
        let b = mtg("b", "Beta", at: 93)
        let p1 = plan([a, b], -100, settings: AlarmSettings(snoozedMeetingIDs: ["a"]))
        let p2 = plan([a, b], 1, state: p1.state)
        #expect(p2.audio == .none)
        let onTime = plan([a, b], 3, state: p2.state)
        #expect(onTime.audio == .play(offset: beat - 90, meetingID: "b"))
        let late = plan([a, b], 10, state: p2.state)
        #expect(late.audio == .play(offset: beat - 83, meetingID: "b"))
    }

    @Test func closedBlockedPeriodsArePrunedAfterRetention() {
        let p1 = plan([], -100, settings: AlarmSettings(mutedThrough: at(0)))
        let p2 = plan([], 1, state: p1.state)
        #expect(p2.state.allAlarmsBlocked.count == 1)
        let kept = plan([], 1 + AlarmPlannerState.blockedPeriodRetention - 0.5, state: p2.state)
        #expect(kept.state.allAlarmsBlocked.count == 1)
        let pruned = plan([], 1 + AlarmPlannerState.blockedPeriodRetention, state: p2.state)
        #expect(pruned.state.allAlarmsBlocked.isEmpty)
    }

    @Test func stateDecodesBlockedPeriodsWithoutScheduledEnd() throws {
        let legacy = Data(#"{"entries":{},"allAlarmsBlocked":[{"from":0}],"snoozed":{}}"#.utf8)
        let decoded = try JSONDecoder().decode(AlarmPlannerState.self, from: legacy)
        #expect(decoded.allAlarmsBlocked == [.init(from: Date(timeIntervalSinceReferenceDate: 0), to: nil)])
    }

    @Test func stateDecodesWithoutBlockedPeriods() throws {
        let legacy = Data(#"{"entries":{}}"#.utf8)
        #expect(try JSONDecoder().decode(AlarmPlannerState.self, from: legacy) == AlarmPlannerState())
    }

    @Test func stateIsCodable() throws {
        let first = mtg("first", at: 0, minutes: 1)
        let second = mtg("second", at: 60 + beat - 10)
        let s = plan([first, second], 55, settings: AlarmSettings(snoozedMeetingIDs: ["x"])).state
        let decoded = try JSONDecoder().decode(AlarmPlannerState.self, from: JSONEncoder().encode(s))
        #expect(decoded == s)
    }
}

@Suite struct SettingsTests {
    let a = mtg("a", "Alpha", at: 0)

    @Test func disabledProducesNothing() {
        let off = AlarmSettings(alarmsEnabled: false)
        for t in [-50.0, -2, 0, 3, 10] {
            let p = plan([a], t, settings: off)
            #expect(p.text == nil)
            #expect(p.audio == .none)
            #expect(p.flash == .none)
        }
        #expect(plan([a], -50, settings: off).nextMeeting == a)
    }

    @Test func mutedProducesNothingUntilMutedThrough() {
        let muted = AlarmSettings(mutedThrough: at(3600))
        for t in [-50.0, -2, 0, 10] {
            let p = plan([a], t, settings: muted)
            #expect(p.text == nil)
            #expect(p.audio == .none)
            #expect(p.flash == .none)
            #expect(p.nextWakeDate == at(3600))
        }
        let b = mtg("b", at: 7200)
        #expect(plan([b], 7200 - 10, settings: muted).audio == .play(offset: beat - 10, meetingID: "b"))
    }

    @Test func snoozedMeetingProducesNothing() {
        let s = AlarmSettings(snoozedMeetingIDs: ["a"])
        for t in [-50.0, -2, 0, 3, 10] {
            let p = plan([a], t, settings: s)
            #expect(p.text == nil)
            #expect(p.audio == .none)
            #expect(p.flash == .none)
        }
        #expect(plan([a], -100, settings: s).nextWakeDate == nil)
    }

    @Test func snoozedAlarmDoesNotCountAsPlaying() {
        let b = mtg("b", "Beta", at: 20)
        #expect(b.start.addingTimeInterval(-beat) < a.start)
        let s = AlarmSettings(snoozedMeetingIDs: ["a"])
        let p = plan([a, b], 20 - 30, settings: s)
        #expect(p.audio == .play(offset: beat - 30, meetingID: "b"))
        #expect(p.text == "Beta in 0:30")
        #expect(p.flash == .none)
        #expect(plan([a, b], 20 - 2, settings: s).flash == .fast)
    }

    @Test func snoozedInProgressMeetingStillMakesNextOneSilent() {
        let first = mtg("first", at: 0, minutes: 30)
        let second = mtg("second", "Review", at: 1800)
        let s = AlarmSettings(snoozedMeetingIDs: ["first"])
        let p = plan([first, second], 1800 - 40, settings: s)
        #expect(p.audio == .none)
        #expect(p.text == "Review in 40 seconds...")
    }

    @Test func snoozingMidAlarmStopsIt() {
        let s = AlarmSettings(snoozedMeetingIDs: ["a"])
        #expect(plan([a], -20, playing: "a", settings: s).audio == .none)
        #expect(plan([a], 1, playing: "a", settings: s).audio == .none)
    }

    @Test func muteRestOfDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let now = try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 28, hour: 15, minute: 12)))
        var s = AlarmSettings()
        s.muteRestOfDay(now: now, calendar: cal)
        let midnight = try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 29)))
        #expect(s.mutedThrough == midnight)
        #expect(s.isMuted(at: now))
        #expect(s.isMuted(at: midnight.addingTimeInterval(-1)))
        #expect(!s.isMuted(at: midnight))
        s.unmute()
        #expect(!s.isMuted(at: now))
    }

    @Test func muteRestOfDayEndsAtLocalMidnightOnShortDSTDay() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "Europe/Berlin"))
        let now = try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 29, hour: 1, minute: 30)))
        var s = AlarmSettings()
        s.muteRestOfDay(now: now, calendar: cal)
        let midnight = try #require(cal.date(from: DateComponents(year: 2026, month: 3, day: 30)))
        #expect(s.mutedThrough == midnight)
        #expect(midnight.timeIntervalSince(cal.startOfDay(for: now)) == 23 * 3600)
    }

    @Test func snoozedMeetingIsStillTheNextMeetingForTheMenu() {
        let s = AlarmSettings(snoozedMeetingIDs: ["a"])
        #expect(plan([a], -3600, settings: s).nextMeeting == a)
        #expect(plan([a], -3600, settings: AlarmSettings(mutedThrough: at(3600))).nextMeeting == a)
    }

    @Test func disabledSchedulesNoWake() {
        #expect(plan([a], -3600, settings: AlarmSettings(alarmsEnabled: false)).nextWakeDate == nil)
    }

    @Test func toggleSnooze() {
        var s = AlarmSettings()
        s.toggleSnooze("x")
        #expect(s.isSnoozed("x"))
        s.toggleSnooze("x")
        #expect(!s.isSnoozed("x"))
        s.setSnoozed(true, meetingID: "y")
        #expect(s.snoozedMeetingIDs == ["y"])
        s.setSnoozed(false, meetingID: "y")
        #expect(s.snoozedMeetingIDs.isEmpty)
    }

    @Test func pruneKeepsSnoozesOfMeetingsMissingFromAFailedFetch() {
        var s = AlarmSettings(snoozedMeetingIDs: ["a", "b"])
        s.prune(meetings: [], now: at(0))
        #expect(s.snoozedMeetingIDs == ["a", "b"])
    }

    @Test func pruneRemovesEndedMeetingsAndExpiredMute() {
        let ended = mtg("ended", at: -3600, minutes: 30)
        let running = mtg("running", at: -60, minutes: 30)
        var s = AlarmSettings(mutedThrough: at(-1), snoozedMeetingIDs: ["ended", "running", "unknown"])
        s.prune(meetings: [ended, running], now: at(0))
        #expect(s.snoozedMeetingIDs == ["running", "unknown"])
        #expect(s.mutedThrough == nil)
        var t = AlarmSettings(mutedThrough: at(10))
        t.prune(meetings: [], now: at(0))
        #expect(t.mutedThrough == at(10))
    }

    @Test func pruneKeepsSnoozeThroughLivePeriodOfShortMeeting() {
        let short = mtg("short", at: -10, minutes: 5.0 / 60)
        let instant = mtg("instant", at: -10, minutes: 0)
        var s = AlarmSettings(snoozedMeetingIDs: ["short", "instant"])
        s.prune(meetings: [short, instant], now: at(0))
        #expect(s.snoozedMeetingIDs == ["short", "instant"])
        #expect(plan([short], 0, settings: s).text == nil)
        s.prune(meetings: [short, instant], now: at(-10 + AlarmPlanner.liveDuration))
        #expect(s.snoozedMeetingIDs.isEmpty)
    }

    @Test func endOfDayOnDayWhoseMidnightWasSkipped() throws {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
        let dstDay = try #require(cal.date(from: DateComponents(year: 2018, month: 11, day: 4, hour: 10)))
        let dayStart = cal.startOfDay(for: dstDay)
        #expect(cal.component(.hour, from: dayStart) == 1)
        let nextMidnight = try #require(cal.date(from: DateComponents(year: 2018, month: 11, day: 5)))
        #expect(AlarmSettings.endOfDay(containing: dstDay, calendar: cal) == nextMidnight)
        var s = AlarmSettings()
        s.muteRestOfDay(now: dstDay, calendar: cal)
        #expect(s.mutedThrough == nextMidnight)
        let early = Meeting(id: "early", title: "early", start: nextMidnight.addingTimeInterval(1800),
                            end: nextMidnight.addingTimeInterval(3600), conferenceURL: link)
        #expect(AlarmPlanner.todayMeetings(meetings: [early], now: dstDay, calendar: cal).isEmpty)
    }

    @Test func settingsAreCodable() throws {
        let s = AlarmSettings(alarmsEnabled: false, mutedThrough: at(5), snoozedMeetingIDs: ["a", "b"])
        #expect(try JSONDecoder().decode(AlarmSettings.self, from: JSONEncoder().encode(s)) == s)
    }
}

@Suite struct TodayListTests {
    var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    func date(_ h: Int, _ m: Int, day: Int = 23, s: Int = 0) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: h, minute: m, second: s))!
    }

    func meeting(_ id: String, _ start: Date, link: URL? = link, allDay: Bool = false,
                 cancelled: Bool = false, declined: Bool = false) -> Meeting {
        Meeting(id: id, title: id, start: start, end: start.addingTimeInterval(1800), isAllDay: allDay,
                isCancelled: cancelled, isDeclinedBySelf: declined, conferenceURL: link)
    }

    @Test func todaysUpcomingQualifyingSortedWithSnoozeState() {
        let now = date(10, 0)
        let ms = [
            meeting("late", date(16, 0)),
            meeting("past", date(9, 0)),
            meeting("liveNow", date(9, 59, s: 45)),
            meeting("justOver", date(9, 59, s: 30)),
            meeting("soon", date(10, 30)),
            meeting("lastMinute", date(23, 59, s: 59)),
            meeting("tomorrow", date(0, 0, day: 24)),
            meeting("nolink", date(11, 0), link: nil),
            meeting("allday", date(12, 0), allDay: true),
            meeting("cancelled", date(12, 0), cancelled: true),
            meeting("declined", date(12, 0), declined: true),
        ]
        let list = AlarmPlanner.todayMeetings(meetings: ms, now: now,
                                              settings: AlarmSettings(snoozedMeetingIDs: ["soon"]), calendar: cal)
        #expect(list.map(\.id) == ["liveNow", "soon", "late", "lastMinute"])
        #expect(list.map(\.isSnoozed) == [false, true, false, false])
        #expect(list.map(\.isLive) == [true, false, false, false])
    }

    @Test func lateEveningNeverShowsTomorrow() {
        let list = AlarmPlanner.todayMeetings(meetings: [meeting("t", date(0, 5, day: 24))],
                                              now: date(23, 50), calendar: cal)
        #expect(list.isEmpty)
    }
}

@Suite struct TitleTests {
    @Test func shortTitleUnchanged() {
        #expect(AlarmPlanner.displayTitle("Standup") == "Standup")
        #expect(AlarmPlanner.displayTitle("  Standup \n") == "Standup")
    }

    @Test func longTitleTruncatedWithEllipsis() {
        let long = "Quarterly business review with the extended leadership team"
        let shown = AlarmPlanner.displayTitle(long)
        #expect(shown.count <= AlarmPlanner.maxTitleLength)
        #expect(shown.hasSuffix("…"))
        #expect(long.hasPrefix(String(shown.dropLast())))
        #expect(plan([mtg("q", long, at: 0)], -16).text == "\(shown) in 0:16")
        #expect(plan([mtg("q", long, at: 0)], 1).text == "\(shown) is live!")
    }

    @Test func exactlyMaxLengthNotTruncated() {
        let title = String(repeating: "x", count: AlarmPlanner.maxTitleLength)
        #expect(AlarmPlanner.displayTitle(title) == title)
    }

    @Test func emptyTitleFallsBack() {
        #expect(AlarmPlanner.displayTitle("   ") == AlarmPlanner.untitledTitle)
    }

    @Test func emojiAreNotSplit() {
        let shown = AlarmPlanner.displayTitle(String(repeating: "👩‍👩‍👧", count: 40))
        #expect(shown.count == AlarmPlanner.maxTitleLength)
    }
}

@Suite struct DeterminismTests {
    @Test func inputOrderDoesNotMatter() {
        let ms = [mtg("a", at: 0), mtg("b", at: 20), mtg("c", at: 3600)]
        for t in stride(from: -200.0, through: 3700, by: 7.3) {
            #expect(plan(ms, t) == plan(ms.reversed(), t))
        }
    }

    @Test func followingStateMatchesStatelessWhenCalendarIsStable() {
        let ms = [mtg("a", at: 0), mtg("b", at: 20), mtg("c", at: 200, minutes: 1), mtg("d", at: 260 + beat - 5)]
        var state = AlarmPlannerState()
        for t in stride(from: -200.0, through: 500, by: 0.7) {
            let p = plan(ms, t, state: state)
            #expect(userVisibleFields(p) == userVisibleFields(plan(ms, t)))
            state = p.state
        }
    }

    @Test func formatting() {
        #expect(AlarmPlanner.formatMinutesSeconds(0) == "0:00")
        #expect(AlarmPlanner.formatMinutesSeconds(16) == "0:16")
        #expect(AlarmPlanner.formatMinutesSeconds(96) == "1:36")
        #expect(AlarmPlanner.formatMinutesSeconds(600) == "10:00")
    }
}
