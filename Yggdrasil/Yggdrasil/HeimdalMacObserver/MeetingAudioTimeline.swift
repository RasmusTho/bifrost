import Accelerate
import Foundation

/// Mixes the microphone and the system output (the meeting's other participants) into one
/// 16 kHz mono 16-bit timeline and cuts it into hub segments of at most 20 seconds.
///
/// Each source delivers buffers stamped with host time. Samples are downmixed to mono, low-pass
/// filtered, resampled to 16 kHz and summed into the timeline at their own time, so two sources with different buffer
/// sizes and clocks line up, and a silent source (no system audio playing) simply adds nothing.
/// Each source is resampled as one continuous stream across its buffers, so buffer edges leave
/// neither gaps nor doubled samples; a jump in its host time starts the stream over.
/// Audio is held back by `latencySeconds` so a late buffer from the slower source still mixes in.
struct MeetingAudioTimeline {
    static let sampleRate = 16_000
    static let maxSegmentSeconds = 20.0

    let segmentSeconds: Double
    let latencySeconds: Double
    private(set) var startTime: Double?
    /// Mixed samples from `emittedFrames` onward.
    private var pending: [Float] = []
    private var emittedFrames = 0
    private var streams: [MeetingAudioInput: Resampler] = [:]

    init(segmentSeconds: Double = 10, latencySeconds: Double = 1) {
        precondition(segmentSeconds > 0 && segmentSeconds <= Self.maxSegmentSeconds)
        self.segmentSeconds = segmentSeconds
        self.latencySeconds = latencySeconds
    }

    /// Adds interleaved float samples that started at `hostTime` seconds.
    mutating func add(
        samples: [Float], channels: Int, sampleRate: Double, hostTime: Double, from input: MeetingAudioInput
    ) {
        guard channels > 0, sampleRate > 0, !samples.isEmpty else { return }
        if startTime == nil { startTime = hostTime }
        guard let startTime else { return }
        let frames = samples.count / channels
        var mono = [Float](repeating: 0, count: frames)
        for frame in 0..<frames {
            var sum: Float = 0
            for channel in 0..<channels { sum += samples[frame * channels + channel] }
            mono[frame] = sum / Float(channels)
        }
        var stream = streams[input] ?? Resampler(sampleRate: sampleRate, startingAt: hostTime - startTime)
        if !stream.continues(sampleRate: sampleRate, at: hostTime - startTime) {
            mix(stream.finish())
            stream = Resampler(sampleRate: sampleRate, startingAt: hostTime - startTime)
        }
        mix(stream.process(mono))
        streams[input] = stream
    }

    /// Sums resampled audio into the timeline; what lies before the last cut segment is too late.
    private mutating func mix(_ chunk: (frame: Int, samples: [Float])) {
        let start = chunk.frame - emittedFrames
        let end = start + chunk.samples.count
        guard end > 0 else { return }
        if end > pending.count { pending.append(contentsOf: repeatElement(0, count: end - pending.count)) }
        for index in max(0, -start)..<chunk.samples.count { pending[start + index] += chunk.samples[index] }
    }

    /// Complete segments whose audio is older than `now - latencySeconds`.
    mutating func segments(now: Double) -> [[Int16]] {
        guard let startTime else { return [] }
        let settled = Int(((now - latencySeconds - startTime) * Double(Self.sampleRate)).rounded(.down))
        let segmentFrames = Int(segmentSeconds * Double(Self.sampleRate))
        var result: [[Int16]] = []
        while settled - emittedFrames >= segmentFrames {
            result.append(take(segmentFrames))
        }
        return result
    }

    /// Everything captured so far as a final segment (on pause or stop), or nil when empty.
    mutating func flush() -> [Int16]? {
        for stream in streams.values {
            var stream = stream
            mix(stream.finish())
        }
        streams = [:]
        guard !pending.isEmpty else { return nil }
        let segmentFrames = Int(segmentSeconds * Double(Self.sampleRate))
        return take(min(pending.count, segmentFrames))
    }

    /// Whether audio is still waiting after a flush (more than one segment's worth).
    var hasPending: Bool { !pending.isEmpty }

    private mutating func take(_ count: Int) -> [Int16] {
        var output = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            let value = index < pending.count ? pending[index] : 0
            output[index] = Int16(max(-1, min(1, value)) * Float(Int16.max))
        }
        pending.removeFirst(min(count, pending.count))
        emittedFrames += count
        return output
    }
}

/// Where a buffer of meeting audio comes from.
enum MeetingAudioInput {
    case microphone
    case system
}

/// Resamples one continuous mono stream to the timeline's 16 kHz grid. A windowed-sinc low-pass
/// removes what 16 kHz cannot carry first, so it does not fold back as noise.
private struct Resampler {
    /// A larger step between a buffer's stamp and the end of the previous one is a real break.
    private static let tolerance = 0.02
    private static let halfTaps = 32

    private let sampleRate: Double
    private let ratio: Double
    private let taps: [Float]
    private let half: Int
    /// Input not used up yet, starting `half` samples before the next output needs it.
    private var input: [Float]
    /// Where the next output sample lies in `input`.
    private var position: Double
    /// The timeline frame of the next output sample.
    private var frame: Int
    /// When the next buffer is expected, in seconds on the timeline.
    private var expected: Double

    init(sampleRate: Double, startingAt time: Double) {
        self.sampleRate = sampleRate
        let target = Double(MeetingAudioTimeline.sampleRate)
        ratio = sampleRate / target
        taps = ratio > 1 ? Self.lowPass(cutoff: 0.45 / ratio) : [1]
        half = taps.count / 2
        input = [Float](repeating: 0, count: half)
        // Host times are not exact to the last digit: a stamp on the grid must stay on it.
        frame = Int((time * target - 1e-4).rounded(.up))
        position = Double(half) + max(0, Double(frame) / target - time) * sampleRate
        expected = time
    }

    func continues(sampleRate: Double, at time: Double) -> Bool {
        sampleRate == self.sampleRate && abs(time - expected) <= Self.tolerance
    }

    /// The output samples `samples` completes, and the timeline frame of the first one.
    mutating func process(_ samples: [Float]) -> (frame: Int, samples: [Float]) {
        expected += Double(samples.count) / sampleRate
        input.append(contentsOf: samples)
        return produce(until: Double(input.count))
    }

    /// The last samples, which were waiting for the input after them.
    mutating func finish() -> (frame: Int, samples: [Float]) {
        let end = Double(input.count)
        input.append(contentsOf: repeatElement(0, count: half + 1))
        return produce(until: end)
    }

    private mutating func produce(until end: Double) -> (frame: Int, samples: [Float]) {
        let first = frame
        var output: [Float] = []
        while position < end - 1e-6 {
            let lower = Int(position)
            let fraction = Float(position - Double(lower))
            let needed = lower + half + (fraction > 0 ? 1 : 0)
            guard needed < input.count else { break }
            var value = filtered(at: lower)
            if fraction > 0 { value += (filtered(at: lower + 1) - value) * fraction }
            output.append(value)
            position += ratio
            frame += 1
        }
        let used = min(input.count, Int(position) - half)
        if used > 0 {
            input.removeFirst(used)
            position -= Double(used)
        }
        return (first, output)
    }

    private func filtered(at index: Int) -> Float {
        if half == 0 { return input[index] }
        return vDSP.dot(input[(index - half)...(index + half)], taps)
    }

    /// A Hann-windowed sinc with unit gain; `cutoff` is a fraction of the input rate.
    private static func lowPass(cutoff: Double) -> [Float] {
        let taps = (-halfTaps...halfTaps).map { offset -> Double in
            let distance = Double(offset)
            let sinc = offset == 0 ? 2 * cutoff : sin(2 * .pi * cutoff * distance) / (.pi * distance)
            return sinc * (0.5 + 0.5 * cos(.pi * distance / Double(halfTaps + 1)))
        }
        let gain = taps.reduce(0, +)
        return taps.map { Float($0 / gain) }
    }
}

/// 16 kHz mono 16-bit PCM WAV, the only format the hub accepts.
enum MeetingWAV {
    static func encode(_ samples: [Int16]) -> Data {
        let dataBytes = samples.count * 2
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append(UInt32(36 + dataBytes))
        data.append(contentsOf: Array("WAVE".utf8))
        data.append(contentsOf: Array("fmt ".utf8))
        append(UInt32(16))
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(UInt32(MeetingAudioTimeline.sampleRate))
        append(UInt32(MeetingAudioTimeline.sampleRate * 2))
        append(UInt16(2))
        append(UInt16(16))
        data.append(contentsOf: Array("data".utf8))
        append(UInt32(dataBytes))
        for sample in samples { append(sample) }
        return data
    }
}
