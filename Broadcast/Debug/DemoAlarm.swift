#if DEBUG
import Foundation

@MainActor
final class DemoAlarm {
    static let title = "Standup"
    static let countdown: TimeInterval = 20
    static let slowFlashAt: TimeInterval = 8
    static let fastFlashAt: TimeInterval = 3
    static let liveTextDuration: TimeInterval = 5
    static let maxClockReadInterval: TimeInterval = 0.1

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

    static func nextTick(remaining: TimeInterval) -> TimeInterval {
        let toBoundary = remaining - remaining.rounded(.down)
        let wait = toBoundary > 0.001 ? toBoundary : 1
        return min(maxClockReadInterval, wait + 0.002)
    }

    func secondsUntilFinalBeat() -> TimeInterval {
        if startedWithAudio, let audio, audio.isPlaying {
            let value = audio.finalBeatOffset - audio.audiblePosition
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
            startedWithAudio = audio.play(fromOffset: Self.playbackStart(finalBeatOffset: audio.finalBeatOffset))
        } else {
            startedWithAudio = false
        }
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let remaining = self.secondsUntilFinalBeat()
                self.update(Self.display(remaining: remaining))
                if remaining <= -Self.liveTextDuration { break }
                try? await Task.sleep(for: .seconds(Self.nextTick(remaining: remaining)))
            }
            guard !Task.isCancelled, let self else { return }
            self.finishCountdownLeavingTuneToRingOut()
        }
    }

    static func playbackStart(finalBeatOffset: TimeInterval) -> TimeInterval {
        finalBeatOffset - countdown
    }

    private func finishCountdownLeavingTuneToRingOut() {
        update(.idle)
        task = nil
    }

    func stop() {
        guard let task else { return }
        task.cancel()
        self.task = nil
        audio?.stop()
        update(.idle)
    }
}
#endif
