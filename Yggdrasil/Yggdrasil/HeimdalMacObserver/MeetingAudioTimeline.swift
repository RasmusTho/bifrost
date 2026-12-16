import Foundation

/// Mixes the microphone and the system output (the meeting's other participants) into one
/// 16 kHz mono 16-bit timeline and cuts it into hub segments of at most 20 seconds.
///
/// Each source delivers buffers stamped with host time. Samples are resampled to 16 kHz, downmixed
/// to mono and summed into the timeline at their own time, so two sources with different buffer
/// sizes and clocks line up, and a silent source (no system audio playing) simply adds nothing.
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

    init(segmentSeconds: Double = 10, latencySeconds: Double = 1) {
        precondition(segmentSeconds > 0 && segmentSeconds <= Self.maxSegmentSeconds)
        self.segmentSeconds = segmentSeconds
        self.latencySeconds = latencySeconds
    }

    /// Adds interleaved float samples that started at `hostTime` seconds.
    mutating func add(samples: [Float], channels: Int, sampleRate: Double, hostTime: Double) {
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
        let ratio = sampleRate / Double(Self.sampleRate)
        let outputFrames = Int(Double(frames) / ratio)
        let offset = Int(((hostTime - startTime) * Double(Self.sampleRate)).rounded())
        for index in 0..<outputFrames {
            let target = offset + index - emittedFrames
            guard target >= 0 else { continue }  // older than what was already sent
            let position = Double(index) * ratio
            let lower = Int(position)
            let upper = min(lower + 1, frames - 1)
            let fraction = Float(position - Double(lower))
            let value = mono[lower] * (1 - fraction) + mono[upper] * fraction
            if target >= pending.count {
                pending.append(contentsOf: repeatElement(0, count: target - pending.count + 1))
            }
            pending[target] += value
        }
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
