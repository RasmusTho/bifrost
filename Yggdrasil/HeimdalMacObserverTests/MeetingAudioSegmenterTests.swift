import Foundation
import XCTest
@testable import HeimdalMacObserver

final class MeetingAudioSegmenterTests: XCTestCase {
    func testMicrophoneAndSystemAudioMixIntoOneSixteenKilohertzMonoTimeline() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0.5)
        // One second of 48 kHz stereo system audio at 0.25 and one of 16 kHz mono mic at 0.25.
        let system = [Float](repeating: 0.25, count: 48_000 * 2)
        timeline.add(samples: system, channels: 2, sampleRate: 48_000, hostTime: 100)
        timeline.add(samples: [Float](repeating: 0.25, count: 16_000), channels: 1, sampleRate: 16_000, hostTime: 100)

        XCTAssertTrue(timeline.segments(now: 101.4).isEmpty, "audio inside the latency window is held back")
        let segments = timeline.segments(now: 101.6)
        XCTAssertEqual(segments.count, 1)
        XCTAssertEqual(segments[0].count, 16_000)
        // Both sources summed: 0.5 of full scale.
        XCTAssertEqual(Double(segments[0][8_000]) / Double(Int16.max), 0.5, accuracy: 0.01)
    }

    func testSourcesAlignByHostTimeAndSilenceAddsNothing() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 1, latencySeconds: 0)
        timeline.add(samples: [Float](repeating: 0.5, count: 8_000), channels: 1, sampleRate: 16_000, hostTime: 10)
        // The system source starts half a second later.
        timeline.add(samples: [Float](repeating: 0.25, count: 8_000), channels: 1, sampleRate: 16_000, hostTime: 10.5)
        let segment = timeline.segments(now: 11)[0]
        XCTAssertEqual(Double(segment[100]) / Double(Int16.max), 0.5, accuracy: 0.01)
        XCTAssertEqual(Double(segment[12_000]) / Double(Int16.max), 0.25, accuracy: 0.01)
    }

    func testSegmentsNeverExceedTwentySecondsAndFlushReturnsTheRest() {
        var timeline = MeetingAudioTimeline(segmentSeconds: 20, latencySeconds: 0)
        timeline.add(samples: [Float](repeating: 0.1, count: 16_000 * 45), channels: 1, sampleRate: 16_000, hostTime: 0)
        let segments = timeline.segments(now: 45)
        XCTAssertEqual(segments.map(\.count), [320_000, 320_000])
        XCTAssertEqual(timeline.flush()?.count, 80_000)
        XCTAssertNil(timeline.flush())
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
