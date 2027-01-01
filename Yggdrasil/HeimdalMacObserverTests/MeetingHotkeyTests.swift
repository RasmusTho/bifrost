import XCTest
@testable import HeimdalMacObserver

@MainActor
final class MeetingHotkeyTests: XCTestCase {
    func testTheHotkeyStartsWhenIdleAndStopsARunningMeeting() {
        XCTAssertEqual(MeetingHotkeyAction.on(.idle), .start)
        XCTAssertEqual(MeetingHotkeyAction.on(.failed("x")), .start)
        XCTAssertEqual(MeetingHotkeyAction.on(.needsNotice), .start)
        XCTAssertEqual(MeetingHotkeyAction.on(.recording), .stop)
        XCTAssertEqual(MeetingHotkeyAction.on(.paused), .stop)
        XCTAssertEqual(MeetingHotkeyAction.on(.recovering), .stop)
        XCTAssertEqual(MeetingHotkeyAction.on(.finishing), .none)
    }

    func testAHotkeyStartNeedsNoFormAndTheNextPressStops() async throws {
        let hub = AcceptingMeetingHub()
        let source = SilentMeetingSource()
        let (listener, directory) = try makeTestListener(hub: hub, source: source)
        defer { try? FileManager.default.removeItem(at: directory) }

        await MeetingHotkeyAction.perform(on: listener)
        XCTAssertEqual(listener.phase, .recording)
        XCTAssertEqual(hub.started.count, 1)
        XCTAssertEqual(hub.started.first?.source, "manual")
        XCTAssertEqual(hub.started.first?.title, "", "no form: the hub names the meeting")

        await MeetingHotkeyAction.perform(on: listener)
        XCTAssertFalse(source.running)
        XCTAssertEqual(listener.phase, .finishing)
    }

    func testAHotkeyStartStillNeedsTheNoticeAcknowledgement() async throws {
        let hub = AcceptingMeetingHub()
        hub.acknowledged = false
        let source = SilentMeetingSource()
        let (listener, directory) = try makeTestListener(hub: hub, source: source)
        defer { try? FileManager.default.removeItem(at: directory) }
        await MeetingHotkeyAction.perform(on: listener)
        XCTAssertEqual(listener.phase, .needsNotice)
        XCTAssertFalse(source.running)
        XCTAssertTrue(hub.started.isEmpty)
    }

    func testTheShortcutIsKeptInUserDefaults() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "meeting-hotkey-\(UUID().uuidString)"))
        XCTAssertEqual(MeetingHotkeyShortcut.stored(in: defaults), .standard)
        let custom = MeetingHotkeyShortcut(keyCode: 1, modifiers: 256)
        custom.store(in: defaults)
        XCTAssertEqual(MeetingHotkeyShortcut.stored(in: defaults), custom)
    }
}
