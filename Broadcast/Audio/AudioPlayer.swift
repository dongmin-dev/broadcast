import AVFoundation
import CoreAudio
import OSLog

@MainActor
protocol AlarmAudio: AnyObject {
    var duration: TimeInterval { get }
    var finalBeatOffset: TimeInterval { get }
    var isPlaying: Bool { get }
    var audiblePosition: TimeInterval { get }
    var outputLatency: TimeInterval { get }
    var volume: Float { get set }
    var resumeAfterOutputChange: (@MainActor (_ heardPosition: TimeInterval) -> Void)? { get set }
    @discardableResult func play(fromOffset offset: TimeInterval) -> Bool
    func stop()
}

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
    private var lastConfirmedRenderedPosition: TimeInterval?
    private var generation = 0
    private var cachedOutputLatency: TimeInterval = 0
    private var deviceListener: AudioObjectPropertyListenerBlock?
    private var configObserver: NSObjectProtocol?
    private var deviceChangePending = false

    private(set) var isPlaying = false

    var volume: Float = 1 {
        didSet { node.volume = volume }
    }

    var resumeAfterOutputChange: (@MainActor (_ heardPosition: TimeInterval) -> Void)?

    init(url: URL) throws {
        self.url = url
        let file = try AVAudioFile(forReading: url)
        self.file = file
        sampleRate = file.processingFormat.sampleRate
        duration = Double(file.length) / sampleRate
        let endOfFile = duration
        finalBeatOffset = (try? FinalBeatDetector.finalBeat(in: url)).flatMap { $0 } ?? endOfFile

        engine.attach(node)
        try engine.connectNode(node, to: engine.mainMixerNode, format: file.processingFormat)
        engine.prepare()
        refreshOutputLatency()
        startObservingOutputDevice()
    }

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

    nonisolated static func startTime(forOffset offset: TimeInterval, duration: TimeInterval) -> TimeInterval? {
        guard offset.isFinite, duration > 0 else { return nil }
        let clamped = max(0, offset)
        return clamped < duration ? clamped : nil
    }

    nonisolated static func alarmOffset(secondsUntilStart: TimeInterval, finalBeatOffset: TimeInterval) -> TimeInterval? {
        guard secondsUntilStart.isFinite, secondsUntilStart <= finalBeatOffset else { return nil }
        return finalBeatOffset - secondsUntilStart
    }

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
        lastConfirmedRenderedPosition = nil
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

    var outputLatency: TimeInterval { cachedOutputLatency }

    private func confirmedRenderedPosition() -> TimeInterval? {
        guard let nodeTime = node.lastRenderTime, nodeTime.isSampleTimeValid,
              let playerTime = node.playerTime(forNodeTime: nodeTime), playerTime.isSampleTimeValid,
              playerTime.sampleTime >= 0
        else { return nil }
        let position = startOffset + Double(playerTime.sampleTime) / playerTime.sampleRate
        lastConfirmedRenderedPosition = position
        return position
    }

    private var renderedPosition: TimeInterval {
        if let confirmed = confirmedRenderedPosition() { return confirmed }
        if let startedAt {
            let elapsed = startedAt.duration(to: .now)
            return startOffset + Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        }
        return startOffset
    }

    var audiblePosition: TimeInterval {
        guard isPlaying else { return 0 }
        return min(duration, max(0, renderedPosition - outputLatency))
    }

    private func refreshOutputLatency() {
        let ioLatency = engine.outputNode.presentationLatency
        cachedOutputLatency = max(0, ioLatency) + Self.defaultOutputSafetyOffsetAndBufferLatency()
    }

    // AVAudioIONode.presentationLatency excludes the device safety offset and IO buffer.
    private static func defaultOutputSafetyOffsetAndBufferLatency() -> TimeInterval {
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

    func handleOutputDeviceChange() {
        deviceChangePending = false
        let wasPlaying = isPlaying
        let position = Self.resumePosition(
            currentRendered: isPlaying ? confirmedRenderedPosition() : nil,
            lastConfirmedRendered: lastConfirmedRenderedPosition,
            startOffset: startOffset, outputLatency: cachedOutputLatency)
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
        refreshOutputLatency()
        guard wasPlaying else { return }
        if let resumeAfterOutputChange {
            resumeAfterOutputChange(position)
        } else {
            play(fromOffset: position + outputLatency)
        }
    }

    nonisolated static func resumePosition(currentRendered: TimeInterval?, lastConfirmedRendered: TimeInterval?,
                                           startOffset: TimeInterval, outputLatency: TimeInterval) -> TimeInterval {
        guard let rendered = currentRendered ?? lastConfirmedRendered else { return startOffset }
        return max(startOffset, rendered - max(0, outputLatency))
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
