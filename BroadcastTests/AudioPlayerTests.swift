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

    @Test func alarmOffsetPutsTheBeatOnTheMeetingStart() {
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 90, finalBeatOffset: 90) == 0)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 20, finalBeatOffset: 90) == 70)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 0, finalBeatOffset: 90) == 90)
        #expect(AudioPlayer.alarmOffset(secondsUntilStart: 91, finalBeatOffset: 90) == nil)
    }
}

@Suite("Final beat detection")
struct FinalBeatDetectorTests {
    /// Decaying noise bursts at the given times, then silence.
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
        let samples = Self.hits(at: [0.5, 1.0, 1.5, 2.0, 2.6], amplitude: [0.8, 0.8, 0.8, 0.8, 0.05],
                                sampleRate: sr, length: 4)
        let beat = try #require(FinalBeatDetector.finalBeat(samples: samples, sampleRate: sr))
        // The weak hit at 2.6 s is below the threshold; the last strong one is at 2.0 s.
        #expect(abs(beat - 2.0) < 0.02)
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
    var currentTime: TimeInterval = 0
    var plays: [TimeInterval] = []
    var stops = 0

    func play(fromOffset offset: TimeInterval) -> Bool {
        plays.append(offset)
        isPlaying = true
        currentTime = offset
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

    /// Measured offline at 90.09 s (spectral flux, see .kitchen/notes.md);
    /// the app measures it again from the file at load time.
    @Test func finalBeatIsMeasuredFromTheAudio() {
        #expect(abs(player.finalBeatOffset - 90.09) < 0.05)
        #expect(player.finalBeatOffset < player.duration)
    }

    @Test func playFromOffsetStartsThereAndStopResets() async throws {
        #expect(player.play(fromOffset: player.finalBeatOffset - 20))
        #expect(player.isPlaying)
        try await Task.sleep(for: .milliseconds(300))
        let expected = player.finalBeatOffset - 20 + 0.3
        // Audible position trails the rendered one by the output latency.
        #expect(abs(player.currentTime - expected) < 0.5)
        #expect(player.outputLatency >= 0)

        player.stop()
        #expect(!player.isPlaying)
        #expect(player.currentTime == 0)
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
        #expect(abs(player.currentTime - 50) < 0.5)
        player.stop()

        player.handleOutputDeviceChange()
        #expect(!player.isPlaying)
    }

    @Test func missingResourceThrows() {
        #expect(throws: AudioPlayer.LoadError.self) {
            _ = try AudioPlayer(bundle: Bundle(for: FakeApplication.self))
        }
    }
}
