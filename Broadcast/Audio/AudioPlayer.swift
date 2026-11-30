import AVFoundation
import CoreAudio
import OSLog

/// What alarms need from the audio service; `AudioPlayer` is the real one,
/// tests use a fake.
@MainActor
protocol AlarmAudio: AnyObject {
    /// Length of the sound in seconds, read from the file.
    var duration: TimeInterval { get }
    /// Position of the tune's final beat, measured from the audio. This is the
    /// alarm lead time: the meeting starts on this beat.
    var finalBeatOffset: TimeInterval { get }
    var isPlaying: Bool { get }
    /// Position in the sound that is audible right now (output latency included).
    var currentTime: TimeInterval { get }
    @discardableResult func play(fromOffset offset: TimeInterval) -> Bool
    func stop()
}

/// Plays the bundled theme tune through `AVAudioEngine`.
///
/// Alarm timing: for a meeting starting in `t` seconds (`t <= finalBeatOffset`)
/// call `play(fromOffset: finalBeatOffset - t)`; the final beat then lands on
/// the meeting start and the tune plays on to its natural end.
///
/// `currentTime` is the *audible* position: rendered position minus the output
/// device's latency (large on Bluetooth), so UI scheduled from it stays in sync
/// with what people hear. When the default output device changes, playback
/// moves to the new device and continues from the same position.
@MainActor
final class AudioPlayer: AlarmAudio {
    enum LoadError: Error {
        case resourceMissing(String)
    }

    static let bundledResourceName = "sound"
    static let bundledResourceExtension = "mp3"

    let url: URL
    let duration: TimeInterval
    let finalBeatOffset: TimeInterval

    private let log = Logger(subsystem: "Broadcast", category: "Audio")
    private let file: AVAudioFile
    private let sampleRate: Double
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()

    private var startOffset: TimeInterval = 0
    private var startedAt: ContinuousClock.Instant?
    private var generation = 0
    private var cachedOutputLatency: TimeInterval = 0
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var configObserver: NSObjectProtocol?
    private var deviceChangePending = false

    private(set) var isPlaying = false

    /// Playback volume, 0...1. Kept across output-device changes.
    var volume: Float = 1 {
        didSet { node.volume = volume }
    }

    init(url: URL) throws {
        self.url = url
        let file = try AVAudioFile(forReading: url)
        self.file = file
        sampleRate = file.processingFormat.sampleRate
        duration = Double(file.length) / sampleRate
        // Fall back to the end of the file (old behaviour) if no beat is found.
        finalBeatOffset = (try? FinalBeatDetector.finalBeat(in: url)).flatMap { $0 } ?? duration

        engine.attach(node)
        try engine.connectNode(node, to: engine.mainMixerNode, format: file.processingFormat)
        engine.prepare()
        startObservingOutputDevice()
    }

    /// Loads `sound.mp3` from `bundle` (the app bundle by default).
    convenience init(bundle: Bundle = .main) throws {
        guard let url = bundle.url(
            forResource: Self.bundledResourceName,
            withExtension: Self.bundledResourceExtension
        ) else {
            throw LoadError.resourceMissing("\(Self.bundledResourceName).\(Self.bundledResourceExtension)")
        }
        try self.init(url: url)
    }

    isolated deinit {
        stopObservingOutputDevice()
        node.stop()
        engine.stop()
    }

    /// Where playback should start for a requested offset, or `nil` when
    /// nothing would be left to play. Negative offsets start at the beginning.
    nonisolated static func startTime(forOffset offset: TimeInterval, duration: TimeInterval) -> TimeInterval? {
        guard offset.isFinite, duration > 0 else { return nil }
        let clamped = max(0, offset)
        return clamped < duration ? clamped : nil
    }

    /// Offset to start playing at for a meeting `secondsUntilStart` away, so the
    /// final beat lands on the start. `nil` if the meeting is too far away.
    nonisolated static func alarmOffset(secondsUntilStart: TimeInterval, finalBeatOffset: TimeInterval) -> TimeInterval? {
        guard secondsUntilStart.isFinite, secondsUntilStart <= finalBeatOffset else { return nil }
        return finalBeatOffset - secondsUntilStart
    }

    /// Starts playing `offset` seconds into the sound (restarting if already
    /// playing) and lets it run to the end. Returns `false` and does nothing
    /// when `offset` is at or past the end, or the output cannot start.
    @discardableResult
    func play(fromOffset offset: TimeInterval = 0) -> Bool {
        guard let start = Self.startTime(forOffset: offset, duration: duration) else { return false }
        generation += 1
        let token = generation
        node.stop()
        if !engine.isRunning {
            do { try engine.start() } catch {
                log.error("Audio engine failed to start: \(error.localizedDescription)")
                isPlaying = false
                return false
            }
        }
        refreshOutputLatency()
        let startFrame = AVAudioFramePosition(start * sampleRate)
        let frameCount = AVAudioFrameCount(max(0, file.length - startFrame))
        guard frameCount > 0 else { return false }
        node.scheduleSegment(file, startingFrame: startFrame, frameCount: frameCount, at: nil,
                             completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.playbackFinished(token: token) }
        }
        node.volume = volume
        do { try node.playAudio() } catch {
            log.error("Audio player failed to start: \(error.localizedDescription)")
            generation += 1
            node.stop()
            isPlaying = false
            return false
        }
        startOffset = start
        startedAt = .now
        isPlaying = true
        return true
    }

    func stop() {
        generation += 1
        isPlaying = false
        startedAt = nil
        node.stop()
        engine.pause()
    }

    private func playbackFinished(token: Int) {
        guard token == generation else { return }
        isPlaying = false
        startedAt = nil
        engine.pause()
    }

    // MARK: - Clock

    /// Seconds of audio between what has been rendered and what is audible.
    var outputLatency: TimeInterval { cachedOutputLatency }

    /// Position the player has rendered up to (ignores output latency).
    private var renderedPosition: TimeInterval {
        if let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
           let playerTime = node.playerTime(forNodeTime: nodeTime), playerTime.isSampleTimeValid,
           playerTime.sampleTime >= 0 {
            return startOffset + Double(playerTime.sampleTime) / playerTime.sampleRate
        }
        if let startedAt {
            let elapsed = startedAt.duration(to: .now)
            return startOffset + Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        }
        return startOffset
    }

    /// Audible position in seconds; 0 when stopped.
    var currentTime: TimeInterval {
        guard isPlaying else { return 0 }
        return min(duration, max(0, renderedPosition - outputLatency))
    }

    private func refreshOutputLatency() {
        let ioLatency = engine.outputNode.presentationLatency
        cachedOutputLatency = max(0, ioLatency) + Self.defaultOutputDeviceExtraLatency()
    }

    /// Safety offset and IO buffer of the default output device, in seconds.
    /// (`presentationLatency` covers device and stream latency only.)
    private static func defaultOutputDeviceExtraLatency() -> TimeInterval {
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = defaultOutputAddress
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr
        else { return 0 }
        func value(_ selector: AudioObjectPropertySelector) -> UInt32 {
            var result: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
            return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &result) == noErr ? result : 0
        }
        var rate: Float64 = 0
        var rateSize = UInt32(MemoryLayout<Float64>.size)
        var rateAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &rateAddress, 0, nil, &rateSize, &rate) == noErr, rate > 0
        else { return 0 }
        let frames = value(kAudioDevicePropertySafetyOffset) + value(kAudioDevicePropertyBufferFrameSize)
        return Double(frames) / rate
    }

    // MARK: - Output device changes

    /// Rebuilds the output so it renders to the current default device,
    /// resuming from the same position if it was playing.
    func handleOutputDeviceChange() {
        deviceChangePending = false
        let wasPlaying = isPlaying
        let position = renderedPosition
        generation += 1
        node.stop()
        engine.stop()
        engine.disconnectNodeOutput(node)
        do {
            try engine.connectNode(node, to: engine.mainMixerNode, format: file.processingFormat)
        } catch {
            log.error("Audio output reconnect failed: \(error.localizedDescription)")
        }
        engine.prepare()
        isPlaying = false
        if wasPlaying {
            play(fromOffset: position)
        } else {
            refreshOutputLatency()
        }
    }

    private func scheduleDeviceChangeHandling() {
        guard !deviceChangePending else { return }
        deviceChangePending = true
        Task { @MainActor [weak self] in self?.handleOutputDeviceChange() }
    }

    private static var defaultOutputAddress: AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
    }

    private func startObservingOutputDevice() {
        var address = Self.defaultOutputAddress
        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.scheduleDeviceChangeHandling() }
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener
        )
        if status == noErr { deviceListener = listener }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleDeviceChangeHandling() }
        }
    }

    private func stopObservingOutputDevice() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = nil
        guard let listener = deviceListener else { return }
        var address = Self.defaultOutputAddress
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main, listener
        )
        deviceListener = nil
    }
}
