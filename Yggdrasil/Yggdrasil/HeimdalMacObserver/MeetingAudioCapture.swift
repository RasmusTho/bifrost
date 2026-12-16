import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// Seconds on the host clock, the time base both capture paths stamp their buffers with.
enum MeetingHostClock {
    static func now() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }
}

/// Captures the microphone (AVAudioEngine) and the system output (ScreenCaptureKit audio, which
/// carries the other meeting participants) on this Mac. Audio goes only to the handler; nothing is
/// written to disk here and no pixels are read (the stream's video output is never consumed).
final class MacMeetingAudioSource: NSObject, MeetingAudioSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case microphoneDenied
        case noDisplay

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                "Microphone access is not allowed for Heimdal. Allow it in System Settings → Privacy & Security."
            case .noDisplay:
                "No display is available for system audio capture."
            }
        }
    }

    private let engine = AVAudioEngine()
    private var stream: SCStream?
    private var handler: MeetingAudioHandler?
    /// Changes on every start and stop, so a system-audio stream started for an earlier run is stopped.
    private var generation = 0
    private let queue = DispatchQueue(label: "heimdal.meeting.system-audio")
    private let lock = NSLock()
    private var running = false

    func start(_ handler: @escaping MeetingAudioHandler) throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            throw CaptureError.microphoneDenied
        }
        self.handler = handler
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, time in
            guard let self, let samples = Self.interleaved(buffer) else { return }
            self.deliver(samples, Int(buffer.format.channelCount), buffer.format.sampleRate,
                         AVAudioTime.seconds(forHostTime: time.hostTime))
        }
        engine.prepare()
        try engine.start()
        running = true
        generation += 1
        let current = generation
        Task { await self.startSystemAudio(generation: current) }
    }

    func stop() {
        lock.lock()
        running = false
        generation += 1
        handler = nil
        let stream = self.stream
        self.stream = nil
        lock.unlock()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        stream?.stopCapture { _ in }
    }

    // MARK: - System audio

    private func startSystemAudio(generation started: Int) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first else { throw CaptureError.noDisplay }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let configuration = SCStreamConfiguration()
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
            lock.lock()
            guard running, generation == started else {
                lock.unlock()
                return
            }
            self.stream = stream
            lock.unlock()
            try await stream.startCapture()
            // A stop (or a stop and a new start) during startCapture: this stream must not run on.
            lock.lock()
            let current = running && generation == started && self.stream === stream
            lock.unlock()
            if !current { try? await stream.stopCapture() }
        } catch {
            // Without Screen Recording permission only the microphone is captured.
            NSLog("Heimdal meeting system audio unavailable: \(error.localizedDescription)")
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        lock.lock()
        let current = stream === self.stream
        lock.unlock()
        guard current, type == .audio, sampleBuffer.isValid,
              let description = sampleBuffer.formatDescription?.audioStreamBasicDescription,
              let samples = Self.interleaved(sampleBuffer, channels: Int(description.mChannelsPerFrame))
        else { return }
        deliver(samples, Int(description.mChannelsPerFrame), description.mSampleRate,
                CMTimeGetSeconds(sampleBuffer.presentationTimeStamp))
    }

    // MARK: - Conversion

    private func deliver(_ samples: [Float], _ channels: Int, _ rate: Double, _ time: Double) {
        lock.lock()
        let handler = running ? self.handler : nil
        lock.unlock()
        handler?(samples, channels, rate, time)
    }

    private static func interleaved(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard let channelData = buffer.floatChannelData else { return nil }
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)
        if buffer.format.isInterleaved {
            return Array(UnsafeBufferPointer(start: channelData[0], count: frames * channels))
        }
        var output = [Float](repeating: 0, count: frames * channels)
        for channel in 0..<channels {
            for frame in 0..<frames { output[frame * channels + channel] = channelData[channel][frame] }
        }
        return output
    }

    private static func interleaved(_ sampleBuffer: CMSampleBuffer, channels: Int) -> [Float]? {
        var result: [Float]?
        try? sampleBuffer.withAudioBufferList { list, _ in
            let buffers = Array(list)
            if buffers.count == 1, let data = buffers[0].mData {
                let count = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
                result = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: count))
                return
            }
            let frames = Int(buffers.first?.mDataByteSize ?? 0) / MemoryLayout<Float>.size
            var output = [Float](repeating: 0, count: frames * buffers.count)
            for (channel, buffer) in buffers.enumerated() {
                guard let data = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                for frame in 0..<frames { output[frame * buffers.count + channel] = data[frame] }
            }
            result = output
        }
        return result
    }
}
