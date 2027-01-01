import Foundation
import XCTest
@testable import HeimdalMacObserver

final class MeetingAudioSegmenterTests: XCTestCase {
    func testMicrophoneAndSystemAudioMixIntoOneSixteenKilohertzMonoTimeline() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0.5)
        // One second of 48 kHz stereo system audio at 0.25 and one of 16 kHz mono mic at 0.25.
        let system = [Float](repeating: 0.25, count: 48_000 * 2)
        timeline.add(samples: system, channels: 2, sampleRate: 48_000, hostTime: 100, from: .system)
        let microphone = [Float](repeating: 0.25, count: 16_000)
        timeline.add(samples: microphone, channels: 1, sampleRate: 16_000, hostTime: 100, from: .microphone)

        XCTAssertTrue(timeline.segments(now: 101.4).isEmpty, "audio inside the latency window is held back")
        let segments = timeline.segments(now: 101.6)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].count, 16_000)
        // Both sources summed: 0.5 of full scale.
        XCTAssertEqual(Double(segments[0][8_000]) / Double(Int16.max), 0.5, accuracy: 0.01)
    }

    func testSourcesAlignByHostTimeAndSilenceAddsNothing() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0)
        let half = [Float](repeating: 0.5, count: 8_000)
        timeline.add(samples: half, channels: 1, sampleRate: 16_000, hostTime: 10, from: .microphone)
        // The system source starts half a second later.
        let quarter = [Float](repeating: 0.25, count: 8_000)
        timeline.add(samples: quarter, channels: 1, sampleRate: 16_000, hostTime: 10.5, from: .system)
        let segment = timeline.segments(now: 11)[0]
        XCTAssertEqual(Double(segment[100]) / Double(Int16.max), 0.5, accuracy: 0.01)
        XCTAssertEqual(Double(segment[12_000]) / Double(Int16.max), 0.25, accuracy: 0.01)
    }

    func testSegmentsNeverExceedTwentySecondsAndFlushReturnsTheRest() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 20, latencySeconds: 0)
        let long = [Float](repeating: 0.1, count: 16_000 * 45)
        timeline.add(samples: long, channels: 1, sampleRate: 16_000, hostTime: 0, from: .microphone)
        let segments = timeline.segments(now: 45)
        XCTAssertEqual(segments.map(\.count), [320_000, 320_000])
        XCTAssertEqual(timeline.flush()?.count, 80_000)
        XCTAssertNil(timeline.flush())
    }

    func testContinuousBuffersLeaveNoGaps() throws {
        // The sizes and rates capture really delivers; 4096 and 1024 frames do not divide evenly by 3.
        for (rate, frames) in [(48_000.0, 4_096), (48_000.0, 1_024), (44_100.0, 4_096), (24_000.0, 1_600)] {
            var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0.5)
            let buffer = [Float](repeating: 0.25, count: frames)
            var time = 50.0
            var count = 0.0
            while time < 53 {
                // Real stamps wobble by a few microseconds.
                let wobble = Int(count).isMultiple(of: 2) ? 4e-6 : -4e-6
                timeline.add(samples: buffer, channels: 1, sampleRate: rate, hostTime: time + wobble, from: .microphone)
                count += 1
                time = 50 + count * Double(frames) / rate
            }
            let segments = timeline.segments(now: 52.6)
            XCTAssertEqual(segments.count, 2)
            let steady = try XCTUnwrap(segments.first?.dropFirst(100)) + segments[1]
            for sample in steady {
                XCTAssertEqual(Double(sample) / Double(Int16.max), 0.25, accuracy: 0.002, "\(rate) Hz")
                if abs(Int(sample) - 8_191) > 65 { return }  // one report is enough
            }
        }
    }

    func testAToneThatSixteenKilohertzCannotCarryIsRemovedAndSpeechIsKept() throws {
        func level(ofTone hertz: Double) throws -> Double {
            var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0)
            let tone = (0..<96_000).map { Float(0.5 * sin(2 * .pi * hertz * Double($0) / 48_000)) }
            timeline.add(samples: tone, channels: 1, sampleRate: 48_000, hostTime: 0, from: .system)
            let segment = try XCTUnwrap(timeline.segments(now: 1.5).first)
            return Double(segment.dropFirst(1_000).map { abs(Int($0)) }.max() ?? 0) / Double(Int16.max)
        }
        XCTAssertLessThan(try level(ofTone: 12_000), 0.01, "would fold back to 4 kHz")
        XCTAssertEqual(try level(ofTone: 1_000), 0.5, accuracy: 0.02)
    }

    func testABreakInTheMicrophoneKeepsLaterAudioInPlace() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 4, latencySeconds: 0)
        let second = [Float](repeating: 0.5, count: 48_000)
        timeline.add(samples: second, channels: 1, sampleRate: 48_000, hostTime: 0, from: .microphone)
        // Another device takes over two seconds later, at another rate.
        let later = [Float](repeating: 0.25, count: 24_000)
        timeline.add(samples: later, channels: 1, sampleRate: 24_000, hostTime: 3, from: .microphone)
        let segment = timeline.segments(now: 4)[0]
        XCTAssertEqual(Double(segment[8_000]) / Double(Int16.max), 0.5, accuracy: 0.01)
        XCTAssertEqual(segment[32_000], 0)
        XCTAssertEqual(Double(segment[56_000]) / Double(Int16.max), 0.25, accuracy: 0.01)
    }

    func testWAVIsSixteenKilohertzMonoSixteenBit() {
        let wav = MeetingWAV.encode([1, -1, 300])
        XCTAssertEqual(String(bytes: wav[0..<4], encoding: .ascii), "RIFF")
        XCTAssertEqual(String(bytes: wav[8..<12], encoding: .ascii), "WAVE")
        func u16(_ offset: Int) -> UInt16 { UInt16(wav[offset]) | UInt16(wav[offset + 1]) << 8 }
        func u32(_ offset: Int) -> UInt32 {
            (0..<4).reduce(UInt32(0)) { $0 | UInt32(wav[offset + $1]) << (8 * UInt32($1)) }
        }
        XCTAssertEqual(u16(20), 1)  // PCM
        XCTAssertEqual(u16(22), 1)  // mono
        XCTAssertEqual(u32(24), 16_000)
        XCTAssertEqual(u16(34), 16)
        XCTAssertEqual(u32(40), 6)
        XCTAssertEqual(wav.count, 44 + 6)
    }
}
