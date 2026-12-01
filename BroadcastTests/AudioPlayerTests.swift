import Foundation
import Testing
@testable import Broadcast

@Suite("AudioPlayer offset handling")
struct AudioPlayerOffsetTests {
    @Test(arguments: [
        (0.0, 95.04, 0.0 as Double?),
        (10.5, 95.04, 10.5),
        (-5, 95.04, 0),
        (95.0, 95.04, 95.0),
        (95.04, 95.04, nil),
        (200, 95.04, nil),
        (.infinity, 95.04, nil),
        (.nan, 95.04, nil),
        (1, 0, nil),
    ])
    func startTime(offset: Double, duration: Double, expected: Double?) {
        #expect(AudioPlayer.startTime(forOffset: offset, duration: duration) == expected)
    }

    @Test(arguments: [
        (50.4 as Double?, 50.3 as Double?, 0.25, 50.15),
        (nil, 50.3, 0.3, 50.0),
        (40.1, nil, 0.3, 40.0),
        (nil, nil, 0.3, 40.0),
    ])
    func aDeviceChangeResumesFromWhatWasLastHeard(current: Double?, lastConfirmed: Double?, latency: Double,
                                                   expected: Double) {
        let position = AudioPlayer.resumePosition(currentRendered: current, lastConfirmedRendered: lastConfirmed,
                                                  startOffset: 40, outputLatency: latency)
        #expect(abs(position - expected) < 1e-9)
    }

    @Test func alarmOffsetPutsTheBeatOnTheMeetingStart() {
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 90, finalBeatOffset: 90) == 0)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 20, finalBeatOffset: 90) == 70)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 0, finalBeatOffset: 90) == 90)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 91, finalBeatOffset: 90) == nil)
    }
}

@Suite("Final beat detection")
struct FinalBeatDetectorTests {
    static func hits(at times: [Double], amplitude: [Float], sampleRate: Double, length: Double) -> [Float] {
        var samples = [Float](repeating: 0, count: Int(length * sampleRate))
        var seed: UInt64 = 42
        for (t, a) in zip(times, amplitude) {
            let start = Int(t * sampleRate)
            for i in 0..<Int(0.3 * sampleRate) where start + i < samples.count {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let noise = Float(Int64(bitPattern: seed) >> 40) / Float(1 << 23)
                samples[start + i] += a * noise * Float(exp(-Double(i) / (0.05 * sampleRate)))
            }
        }
        return samples
    }

    @Test func findsTheLastStrongHit() throws {
        let sr = 48_000.0
        let lastStrongHit = 2.0
        let weakTrailingHit = 2.6
        let samples = Self.hits(at: [0.5, 1.0, 1.5, lastStrongHit, weakTrailingHit], amplitude: [0.8, 0.8, 0.8, 0.8, 0.05],
                                sampleRate: sr, length: 4)
        let beat = try #require(FinalBeatDetector.finalBeat(samples: samples, sampleRate: sr))
        #expect(abs(beat - lastStrongHit) < 0.02)
    }

    @Test func silenceHasNoBeat() {
        #expect(FinalBeatDetector.finalBeat(samples: [Float](repeating: 0, count: 48_000), sampleRate: 48_000) == nil)
    }
}

@MainActor
final class FakeAlarmAudio: AlarmAudio {
    var duration: TimeInterval = 95.03
    var finalBeatOffset: TimeInterval = 90.09
    var isPlaying = false
    var audiblePosition: TimeInterval = 0
    var outputLatency: TimeInterval = 0
    var volume: Float = 1
    var playSucceeds = true
    var plays: [TimeInterval] = []
    var stops = 0
    var resumeAfterOutputChange: (@MainActor (_ heardPosition: TimeInterval) -> Void)?

    func changeOutput(latency: TimeInterval) {
        let heard = audiblePosition
        isPlaying = false
        outputLatency = latency
        resumeAfterOutputChange?(heard)
    }

    func play(fromOffset offset: TimeInterval) -> Bool {
        plays.append(offset)
        guard playSucceeds else {
            isPlaying = false
            return false
        }
        isPlaying = true
        audiblePosition = max(0, offset - outputLatency)
        return true
    }

    func stop() {
        stops += 1
        isPlaying = false
    }
}

@MainActor
@Suite("AudioPlayer with bundled sound", .serialized)
struct AudioPlayerBundledTests {
    let player: AudioPlayer

    init() throws {
        player = try AudioPlayer(bundle: Bundle(for: AppDelegate.self))
        player.volume = 0
    }

    @Test func durationIsReadFromTheFile() {
        #expect(player.duration > 94.9)
        #expect(player.duration < 95.2)
    }

    @Test func finalBeatIsMeasuredFromTheAudio() {
        let measuredOfflineFinalBeat = 90.09
        #expect(abs(player.finalBeatOffset - measuredOfflineFinalBeat) < 0.05)
        #expect(player.finalBeatOffset < player.duration)
    }

    @Test func playFromOffsetStartsThereAndStopResets() async throws {
        #expect(player.play(fromOffset: player.finalBeatOffset - 20))
        #expect(player.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        let renderedPosition = player.finalBeatOffset - 20 + 0.3
        let toleranceIncludingOutputLatency = 0.5
        #expect(abs(player.audiblePosition - renderedPosition) < toleranceIncludingOutputLatency)
        #expect(player.outputLatency >= 0)

        player.stop()
        #expect(!player.isPlaying)
        #expect(player.audiblePosition == 0)
    }

    @Test func playsToTheNaturalEnd() async throws {
        #expect(player.play(fromOffset: player.duration - 0.3))
        try await Task.sleep(for: .seconds(1.5))
        #expect(!player.isPlaying)
    }

    @Test func playPastTheEndDoesNothing() {
        #expect(!player.play(fromOffset: player.duration))
        #expect(!player.isPlaying)
    }

    @Test func outputDeviceChangeKeepsPlayingFromSamePosition() {
        player.play(fromOffset: 50)
        player.handleOutputDeviceChange()
        #expect(player.isPlaying)
        #expect(abs(player.audiblePosition - 50) < 0.5)
        player.stop()

        player.handleOutputDeviceChange()
        #expect(!player.isPlaying)
    }

    @Test func anOutputChangeHandsTheResumeToItsOwner() {
        var resumedFrom: TimeInterval?
        player.resumeAfterOutputChange = { resumedFrom = $0 }
        player.play(fromOffset: 50)
        player.handleOutputDeviceChange()
        #expect(abs((resumedFrom ?? 0) - 50) < 0.5)
        #expect(!player.isPlaying)
    }

    @Test func missingResourceThrows() {
        #expect(throws: AudioPlayer.LoadError.self) {
            _ = try AudioPlayer(bundle: Bundle(for: FakeApplication.self))
        }
    }
}
