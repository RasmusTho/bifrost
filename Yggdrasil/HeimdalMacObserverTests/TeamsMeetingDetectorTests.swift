import XCTest
@testable import HeimdalMacObserver

final class TeamsMeetingDetectorTests: XCTestCase {
    private func detect(
        processes: [AudioProcessState], windows: [WindowTitle], includeWeb: Bool = true
    ) -> TeamsMeetingSignal {
        TeamsMeetingDetector.signal(processes: processes, windows: windows, includeWeb: includeWeb)
    }

    private let meetingWindow = WindowTitle(bundleID: "com.microsoft.teams2", title: "Orion weekly | Microsoft Teams")
    private let chatWindow = WindowTitle(bundleID: "com.microsoft.teams2", title: "Chat | Microsoft Teams")

    func testTeamsUsingTheMicrophoneIsAMeetingNamedByItsWindow() {
        let signal = detect(
            processes: [AudioProcessState(bundleID: "com.microsoft.teams2", isRunningInput: true)],
            windows: [chatWindow, meetingWindow]
        )
        XCTAssertEqual(signal, TeamsMeetingSignal(inMeeting: true, title: "Orion weekly"))
    }

    func testAHelperProcessCountsAndANavigationWindowIsNoTitle() {
        let signal = detect(
            processes: [AudioProcessState(bundleID: "com.microsoft.teams2.helper", isRunningInput: true)],
            windows: [chatWindow]
        )
        XCTAssertEqual(signal, TeamsMeetingSignal(inMeeting: true, title: nil))
    }

    func testTeamsWithoutMicrophoneOrAnotherAppWithMicrophoneIsNoMeeting() {
        XCTAssertEqual(
            detect(
                processes: [AudioProcessState(bundleID: "com.microsoft.teams2", isRunningInput: false)],
                windows: [meetingWindow]
            ),
            .none
        )
        XCTAssertEqual(
            detect(
                processes: [AudioProcessState(bundleID: "us.zoom.xos", isRunningInput: true)],
                windows: [meetingWindow]
            ),
            .none
        )
        XCTAssertEqual(
            detect(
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
            detect(processes: [browser], windows: [webMeeting]),
            TeamsMeetingSignal(inMeeting: true, title: "Design review")
        )
        XCTAssertEqual(
            detect(
                processes: [browser],
                windows: [WindowTitle(bundleID: "com.google.Chrome", title: "Google Meet")]
            ),
            .none
        )
        // A Teams chat tab never starts a meeting; it only keeps one going that a named meeting
        // window started.
        XCTAssertEqual(
            detect(
                processes: [browser],
                windows: [WindowTitle(bundleID: "com.google.Chrome", title: "Chat | Microsoft Teams")]
            ),
            TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        )
        // Another call service open in the browser: Teams being open keeps nothing going.
        XCTAssertEqual(
            detect(
                processes: [browser],
                windows: [
                    WindowTitle(bundleID: "com.google.Chrome", title: "Meet - abc-defg-hij"),
                    WindowTitle(bundleID: "com.google.Chrome", title: "Calendar | Microsoft Teams")
                ]
            ),
            .none
        )
    }

    func testACallInOneBrowserIsNotATeamsMeetingNamedInAnother() {
        let chromeCall = AudioProcessState(bundleID: "com.google.Chrome.helper", isRunningInput: true)
        let teams = WindowTitle(bundleID: "com.apple.Safari", title: "Design review | Microsoft Teams")
        XCTAssertEqual(
            detect(processes: [chromeCall], windows: [teams]),
            .none,
            "only the browser using the microphone can be in the Teams meeting"
        )
    }

    func testANamedTeamsWindowBesideAnotherCallInTheSameBrowserIsNoMeeting() {
        let chrome = AudioProcessState(bundleID: "com.google.Chrome.helper", isRunningInput: true)
        let teams = WindowTitle(bundleID: "com.google.Chrome", title: "Design review | Microsoft Teams")
        let meet = WindowTitle(bundleID: "com.google.Chrome", title: "Meet - abc-defg-hij")
        XCTAssertEqual(detect(processes: [chrome], windows: [teams, meet]), .none)
        // An article about another call service is no call.
        let article = WindowTitle(bundleID: "com.google.Chrome", title: "How Zoom grew up")
        XCTAssertEqual(
            detect(processes: [chrome], windows: [teams, article]),
            TeamsMeetingSignal(inMeeting: true, title: "Design review")
        )
    }

    func testTeamsOnTheWebCountsOnlyWhenAskedFor() {
        let chrome = AudioProcessState(bundleID: "com.google.Chrome.helper", isRunningInput: true)
        let teams = WindowTitle(bundleID: "com.google.Chrome", title: "Design review | Microsoft Teams")
        XCTAssertEqual(detect(processes: [chrome], windows: [teams], includeWeb: false), .none)
        XCTAssertFalse(TeamsMeetingDetector.mayBeInMeeting([chrome], includeWeb: false), "titles are not even read")
        // The Teams app never needs the web setting.
        let app = AudioProcessState(bundleID: "com.microsoft.teams2", isRunningInput: true)
        XCTAssertTrue(detect(processes: [app], windows: [], includeWeb: false).inMeeting)
        XCTAssertTrue(TeamsMeetingDetector.mayBeInMeeting([app], includeWeb: false))
    }

    func testSwedishAndUnreadCountedNavigationIsNoMeetingName() {
        for title in ["Kalender | Microsoft Teams", "(2) Chatt | Microsoft Teams", "(9+) Microsoft Teams"] {
            XCTAssertNil(TeamsMeetingDetector.meetingTitle([WindowTitle(bundleID: "com.google.Chrome", title: title)]))
        }
        XCTAssertEqual(
            TeamsMeetingDetector.meetingTitle(
                [WindowTitle(bundleID: "com.google.Chrome", title: "(1) Orion weekly | Microsoft Teams")]
            ),
            "Orion weekly"
        )
    }
}
