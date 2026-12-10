import XCTest
@testable import HeimdalMacObserver

final class TeamsMeetingDetectorTests: XCTestCase {
    private let meetingWindow = WindowTitle(bundleID: "com.microsoft.teams2", title: "Orion weekly | Microsoft Teams")
    private let chatWindow = WindowTitle(bundleID: "com.microsoft.teams2", title: "Chat | Microsoft Teams")

    func testTeamsUsingTheMicrophoneIsAMeetingNamedByItsWindow() {
        let signal = TeamsMeetingDetector.signal(
            processes: [AudioProcessState(bundleID: "com.microsoft.teams2", isRunningInput: true)],
            windows: [chatWindow, meetingWindow]
        )
        XCTAssertEqual(signal, TeamsMeetingSignal(inMeeting: true, title: "Orion weekly"))
    }

    func testAHelperProcessCountsAndANavigationWindowIsNoTitle() {
        let signal = TeamsMeetingDetector.signal(
            processes: [AudioProcessState(bundleID: "com.microsoft.teams2.helper", isRunningInput: true)],
            windows: [chatWindow]
        )
        XCTAssertEqual(signal, TeamsMeetingSignal(inMeeting: true, title: nil))
    }

    func testTeamsWithoutMicrophoneOrAnotherAppWithMicrophoneIsNoMeeting() {
        XCTAssertEqual(
            TeamsMeetingDetector.signal(
                processes: [AudioProcessState(bundleID: "com.microsoft.teams2", isRunningInput: false)],
                windows: [meetingWindow]
            ),
            .none
        )
        XCTAssertEqual(
            TeamsMeetingDetector.signal(
                processes: [AudioProcessState(bundleID: "us.zoom.xos", isRunningInput: true)],
                windows: [meetingWindow]
            ),
            .none
        )
        XCTAssertEqual(
            TeamsMeetingDetector.signal(
                processes: [AudioProcessState(bundleID: "com.microsoft.teams2x", isRunningInput: true)],
                windows: []
            ),
            .none,
            "only Teams' own bundle and its helpers count"
        )
    }

    func testTeamsOnTheWebNeedsTheBrowserMicrophoneAndATeamsWindow() {
        let browser = AudioProcessState(bundleID: "com.google.Chrome.helper", isRunningInput: true)
        let webMeeting = WindowTitle(bundleID: "com.google.Chrome", title: "Design review | Microsoft Teams")
        XCTAssertEqual(
            TeamsMeetingDetector.signal(processes: [browser], windows: [webMeeting]),
            TeamsMeetingSignal(inMeeting: true, title: "Design review")
        )
        XCTAssertEqual(
            TeamsMeetingDetector.signal(
                processes: [browser],
                windows: [WindowTitle(bundleID: "com.google.Chrome", title: "Google Meet")]
            ),
            .none
        )
        // A Teams chat tab beside another call in the browser does not start a Teams meeting (review
        // P1); it only keeps one going that a named meeting window started.
        XCTAssertEqual(
            TeamsMeetingDetector.signal(
                processes: [browser],
                windows: [
                    WindowTitle(bundleID: "com.google.Chrome", title: "Meet - Standup"),
                    WindowTitle(bundleID: "com.google.Chrome", title: "Chat | Microsoft Teams")
                ]
            ),
            TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        )
    }
}
