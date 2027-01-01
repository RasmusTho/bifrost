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
///
/// Both paths can stop on their own. An audio device change stops the engine, which is reported as
/// `.microphoneInterrupted` for the owner to `restart`. A stopped system stream is started again
/// here, unless the user stopped or denied it; either way the microphone goes on.
final class MacMeetingAudioSource: NSObject, MeetingAudioSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case microphoneDenied
        case noInput
        case noDisplay

        var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                "Microphone access is not allowed for Heimdal. Allow it in System Settings → Privacy & Security."
            case .noInput:
                "No microphone is available."
            case .noDisplay:
                "No display is available for system audio capture."
            }
        }
    }

    /// A new engine for every start: an engine that lived through a device change may keep the old
    /// device's format, and a tap with the wrong format crashes.
    private var engine: AVAudioEngine?
    private var engineObserver: NSObjectProtocol?
    private var stream: SCStream?
    private var handler: MeetingAudioHandler?
    private var onEvent: (@Sendable (MeetingAudioEvent) -> Void)?
    /// Changes on every start and stop, so a system-audio stream started for an earlier run is stopped.
    private var generation = 0
    private let queue = DispatchQueue(label: "heimdal.meeting.system-audio")
    private let lock = NSLock()
    private var running = false

    func start(_ handler: @escaping MeetingAudioHandler, onEvent: @escaping @Sendable (MeetingAudioEvent) -> Void)
        throws {
        lock.lock()
        defer { lock.unlock() }
        guard !running else { return }
        try startEngine()
        self.handler = handler
        self.onEvent = onEvent
        running = true
        generation += 1
        let current = generation
        Task { await self.startSystemAudio(generation: current) }
    }

    func restart() throws {
        tearDownEngine()
        lock.lock()
        defer { lock.unlock() }
        guard running else { return }
        try startEngine()
    }

    func stop() {
        lock.lock()
        running = false
        generation += 1
        handler = nil
        onEvent = nil
        let stream = self.stream
        self.stream = nil
        lock.unlock()
        tearDownEngine()
        stream?.stopCapture { _ in }
    }

    // MARK: - Microphone

    /// Called with the lock held.
    private func startEngine() throws {
        guard AVCaptureDevice.authorizationStatus(for: .audio) != .denied else {
            throw CaptureError.microphoneDenied
        }
        let engine = AVAudioEngine()
        let input = engine.inputNode
        // While a device is being switched the input briefly has no format; a tap on it would crash.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw CaptureError.noInput }
        input.installTap(onBus: 0, bufferSize: 4_096, format: nil) { [weak self] buffer, time in
            guard let self, let samples = Self.interleaved(buffer) else { return }
            self.deliver(samples, Int(buffer.format.channelCount), buffer.format.sampleRate,
                         AVAudioTime.seconds(forHostTime: time.hostTime), .microphone)
        }
        // Watched before the start, so a change during it is not missed.
        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.report(.microphoneInterrupted)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            NotificationCenter.default.removeObserver(observer)
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        engineObserver = observer
    }

    /// Called without the lock: stopping waits for a tap that may be delivering.
    private func tearDownEngine() {
        lock.lock()
        let engine = self.engine
        let observer = engineObserver
        self.engine = nil
        engineObserver = nil
        lock.unlock()
        if let observer { NotificationCenter.default.removeObserver(observer) }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
    }

    /// Tells the owner on another thread: the engine must not be torn down inside its own notification.
    private func report(_ event: MeetingAudioEvent) {
        DispatchQueue.global().async { [self] in
            lock.lock()
            let onEvent = self.onEvent
            lock.unlock()
            onEvent?(event)
        }
    }

    // MARK: - System audio

    private func startSystemAudio(generation started: Int) async {
        var created: SCStream?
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
            guard adopt(stream, generation: started) else { return }
            created = stream
            try await stream.startCapture()
            // A stop (or a stop and a new start) during startCapture: this stream must not run on.
            if isCurrent(stream) {
                report(.systemAudio(problem: nil))
            } else {
                try? await stream.stopCapture()
            }
        } catch {
            systemAudioEnded(created, generation: started, error: error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        let current = generation
        lock.unlock()
        systemAudioEnded(stream, generation: current, error: error)
    }

    /// Reports the loss once and starts the stream again after a moment, where that can help.
    private func systemAudioEnded(_ ended: SCStream?, generation started: Int, error: Error) {
        lock.lock()
        let current = running && generation == started && stream === ended
        if current { stream = nil }
        lock.unlock()
        guard current else { return }
        NSLog("Heimdal meeting system audio unavailable: \(error.localizedDescription)")
        switch (error as? SCStreamError)?.code {
        case .userDeclined:
            report(.systemAudio(problem: "Only your microphone is recorded: allow Screen & System Audio Recording "
                + "for Heimdal in System Settings → Privacy & Security to record the other participants."))
        case .userStopped:
            report(.systemAudio(problem: "Only your microphone is recorded: system audio was turned off. "
                + "Pause and resume to record the other participants again."))
        default:
            report(.systemAudio(problem: "Only your microphone is recorded right now. "
                + "Trying to get the other participants' audio back…"))
            Task {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await self.startSystemAudio(generation: started)
            }
        }
    }

    /// Makes `stream` the current one, unless capture was stopped or started anew meanwhile.
    private func adopt(_ stream: SCStream, generation started: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running, generation == started else { return false }
        self.stream = stream
        return true
    }

    private func isCurrent(_ stream: SCStream) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return self.stream === stream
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
                CMTimeGetSeconds(sampleBuffer.presentationTimeStamp), .system)
    }

    // MARK: - Conversion

    /// The lock is held while the audio is handed over, so nothing arrives after `stop` returned.
    private func deliver(
        _ samples: [Float], _ channels: Int, _ rate: Double, _ time: Double, _ input: MeetingAudioInput
    ) {
        lock.lock()
        defer { lock.unlock() }
        if running { handler?(samples, channels, rate, time, input) }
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
