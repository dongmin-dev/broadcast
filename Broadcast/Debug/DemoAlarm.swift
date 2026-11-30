#if DEBUG
import Foundation

/// Debug-only fake alarm: a 20-second countdown that drives the status item
/// and the audio like a real alarm, so the look can be checked without a
/// calendar.
///
/// The countdown is read from the audio clock (`AlarmAudio.currentTime`, which
/// includes output latency), not from the wall clock, so "is live!" appears on
/// the audible final beat on any output device, including Bluetooth. The tune
/// then plays on to its natural end.
@MainActor
final class DemoAlarm {
    static let title = "Standup"
    static let countdown: TimeInterval = 20
    static let slowFlashAt: TimeInterval = 8
    static let fastFlashAt: TimeInterval = 3
    /// How long "is live!" stays up before returning to idle.
    static let liveHold: TimeInterval = 5
    /// Longest sleep between clock reads, so device changes re-sync quickly.
    static let maxTick: TimeInterval = 0.1

    private let audio: AlarmAudio?
    private let update: @MainActor (StatusItemDisplay) -> Void
    private var task: Task<Void, Never>?
    private var startedWithAudio = false
    private var anchor: (remaining: TimeInterval, at: ContinuousClock.Instant) = (countdown, .now)

    var isRunning: Bool { task != nil }

    init(audio: AlarmAudio?, update: @escaping @MainActor (StatusItemDisplay) -> Void) {
        self.audio = audio
        self.update = update
    }

    /// What the status item shows with `remaining` seconds to the meeting.
    /// Text and flash change on whole seconds of the rounded-up countdown.
    static func display(remaining: TimeInterval) -> StatusItemDisplay {
        if remaining <= 0 {
            return StatusItemDisplay(text: StatusItemDisplay.liveText(title: title), flash: .none)
        }
        let shown = remaining.rounded(.up)
        let flash: StatusItemDisplay.Flash =
            shown <= fastFlashAt ? .fast : shown <= slowFlashAt ? .slow : .none
        return StatusItemDisplay(
            text: StatusItemDisplay.countdownText(title: title, remaining: remaining),
            flash: flash
        )
    }

    /// Seconds to sleep before the display can next change.
    static func nextTick(remaining: TimeInterval) -> TimeInterval {
        let toBoundary = remaining - remaining.rounded(.down)
        let wait = toBoundary > 0.001 ? toBoundary : 1
        return min(maxTick, wait + 0.002)
    }

    /// Seconds until the meeting, read from the audio clock while the tune
    /// plays, otherwise continued on the wall clock from the last reading.
    func remaining() -> TimeInterval {
        if startedWithAudio, let audio, audio.isPlaying {
            let value = audio.finalBeatOffset - audio.currentTime
            anchor = (value, .now)
            return value
        }
        let elapsed = anchor.at.duration(to: .now)
        return anchor.remaining - (Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18)
    }

    func start() {
        stop()
        anchor = (Self.countdown, .now)
        if let audio {
            // Start so that the final beat lands when the countdown hits zero.
            startedWithAudio = audio.play(fromOffset: audio.finalBeatOffset - Self.countdown)
        } else {
            startedWithAudio = false
        }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = self.remaining()
                self.update(Self.display(remaining: remaining))
                if remaining <= -Self.liveHold { break }
                try? await Task.sleep(for: .seconds(Self.nextTick(remaining: remaining)))
            }
            guard !Task.isCancelled, let self else { return }
            // Leave the tune playing to its natural end.
            self.update(.idle)
            self.task = nil
        }
    }

    /// Cancels the demo and stops the tune.
    func stop() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        audio?.stop()
        update(.idle)
    }
}
#endif
