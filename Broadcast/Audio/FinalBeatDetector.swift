import AVFoundation
import Accelerate

/// Finds the tune's final beat: the last strong onset in the tail of the file.
///
/// Method (same as the offline measurement recorded in `.kitchen/notes.md`):
/// decode the last `tailSeconds` to mono, take 1024-sample Hann-windowed DFT
/// frames every 5 ms, compute linear-magnitude spectral flux (sum of positive
/// changes of `|X|` between frames, so loud hits score higher than quiet
/// ones after silence), pick flux peaks that are
/// local maxima within ±50 ms, and return the last peak whose flux is at least
/// `relativeThreshold` of the strongest flux in the analysed range.
nonisolated enum FinalBeatDetector {
    static let frameSize = 1024
    static let tailSeconds: Double = 15
    static let hopSeconds: Double = 0.005
    static let peakRadiusSeconds: Double = 0.05
    static let relativeThreshold: Float = 0.7

    /// The final beat of the audio file at `url`, in seconds from its start.
    static func finalBeat(in url: URL) throws -> TimeInterval? {
        let file = try AVAudioFile(forReading: url)
        let sampleRate = file.processingFormat.sampleRate
        let tailFrames = AVAudioFramePosition(tailSeconds * sampleRate)
        let start = max(0, file.length - tailFrames)
        file.framePosition = start
        let count = AVAudioFrameCount(file.length - start)
        guard count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count)
        else { return nil }
        try file.read(into: buffer, frameCount: count)
        guard let channels = buffer.floatChannelData else { return nil }

        let frames = Int(buffer.frameLength)
        let channelCount = Int(buffer.format.channelCount)
        var mono = [Float](repeating: 0, count: frames)
        for c in 0..<channelCount {
            vDSP.add(mono, UnsafeBufferPointer(start: channels[c], count: frames), result: &mono)
        }
        vDSP.multiply(1 / Float(channelCount), mono, result: &mono)

        guard let beat = finalBeat(samples: mono, sampleRate: sampleRate) else { return nil }
        return Double(start) / sampleRate + beat
    }

    /// The final beat of mono `samples`, in seconds from the first sample.
    static func finalBeat(samples: [Float], sampleRate: Double) -> TimeInterval? {
        let n = frameSize
        let hop = max(1, Int(hopSeconds * sampleRate))
        guard samples.count > n + hop,
              let dft = try? vDSP.DiscreteFourierTransform(
                  count: n, direction: .forward, transformType: .complexComplex, ofType: Float.self)
        else { return nil }

        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: n, isHalfWindow: false)
        let zeros = [Float](repeating: 0, count: n)
        var previous: [Float]?
        var flux: [Float] = []
        var times: [Double] = []

        var offset = 0
        while offset + n <= samples.count {
            let frame = vDSP.multiply(samples[offset..<(offset + n)], window)
            let (re, im) = dft.transform(real: frame, imaginary: zeros)
            var magnitude = [Float](repeating: 0, count: n / 2)
            for k in 0..<(n / 2) {
                let power: Float = re[k] * re[k] + im[k] * im[k]
                magnitude[k] = power.squareRoot()
            }
            if let previous {
                var sum: Float = 0
                for k in 0..<(n / 2) { sum += max(0, magnitude[k] - previous[k]) }
                flux.append(sum)
            } else {
                flux.append(0)
            }
            previous = magnitude
            times.append((Double(offset) + Double(n) / 2) / sampleRate)
            offset += hop
        }

        guard let strongest = flux.max(), strongest > 0 else { return nil }
        let radius = max(1, Int(peakRadiusSeconds / hopSeconds))
        let threshold = strongest * relativeThreshold
        for k in stride(from: flux.count - 1, through: 0, by: -1) where flux[k] >= threshold {
            let lo = max(0, k - radius), hi = min(flux.count - 1, k + radius)
            if flux[lo...hi].max() == flux[k] { return times[k] }
        }
        return nil
    }
}
