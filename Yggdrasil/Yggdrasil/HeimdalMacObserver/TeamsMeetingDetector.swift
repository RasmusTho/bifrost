import CoreAudio
import Foundation
import ScreenCaptureKit

/// A process's audio state as Core Audio reports it.
struct AudioProcessState: Equatable {
    let bundleID: String
    let isRunningInput: Bool
}

/// A window's owner and title (metadata only; no pixels are read).
struct WindowTitle: Equatable {
    let bundleID: String
    let title: String
}

/// Whether a Teams meeting is running, and its window title for the default meeting title.
struct TeamsMeetingSignal: Equatable {
    let inMeeting: Bool
    let title: String?
    /// Not enough to start a meeting, but keeps a running one going: the browser still uses the
    /// microphone and Teams is still open (the user looked at Chat or Calendar mid-meeting).
    var sustains = false
    /// Teams or a browser is using the microphone, whatever the window titles say.
    var micActive = false

    static let none = TeamsMeetingSignal(inMeeting: false, title: nil)
}

/// Detects a Teams meeting from process audio state and window titles only.
///
/// - The Teams app (`com.microsoft.teams2`, or classic `com.microsoft.teams`, including their
///   helper processes) using audio input is in a call or meeting.
/// - Teams on the web counts when a browser uses audio input and that same browser has a Microsoft
///   Teams window that names a meeting, with no other call service's window open in it. Titles
///   cannot always tell whose call uses the microphone, so this only counts when asked for.
enum TeamsMeetingDetector {
    static let teamsBundlePrefixes = ["com.microsoft.teams2", "com.microsoft.teams"]
    static let browserBundlePrefixes = [
        "com.google.Chrome", "com.microsoft.edgemac", "com.apple.Safari",
        "org.mozilla.firefox", "company.thebrowser.Browser", "com.brave.Browser"
    ]
    static let teamsTitleMarker = "Microsoft Teams"
    /// How other call services title their browser windows.
    static let otherCallTitlePrefixes = [
        "Meet - ", "Meet – ", "Google Meet", "Zoom", "Webex", "Cisco Webex", "Whereby", "Jitsi Meet"
    ]
    /// Teams' own navigation windows, never a meeting's name.
    static let navigationTitles: Set<String> = [
        "Chat", "Activity", "Calendar", "Teams", "Calls", "Files", "Microsoft Teams",
        "Chatt", "Aktivitet", "Kalender", "Team", "Samtal", "Filer"
    ]

    static func signal(
        processes: [AudioProcessState], windows: [WindowTitle], includeWeb: Bool
    ) -> TeamsMeetingSignal {
        let inputs = processes.filter(\.isRunningInput).map(\.bundleID)
        if inputs.contains(where: { matches($0, teamsBundlePrefixes) }) {
            let appWindows = windows.filter { matches($0.bundleID, teamsBundlePrefixes) }
            return TeamsMeetingSignal(inMeeting: true, title: meetingTitle(appWindows))
        }
        guard includeWeb else { return .none }
        // Only the browser that uses the microphone can be in the meeting.
        let web = browserBundlePrefixes
            .filter { browser in inputs.contains { matches($0, [browser]) } }
            .map { browser in webSignal(windows.filter { matches($0.bundleID, [browser]) }) }
        return web.first(where: \.inMeeting) ?? web.first(where: \.sustains) ?? .none
    }

    /// What one microphone-using browser's windows say. Beside another call service's window the
    /// microphone may belong to that call, so Teams is not assumed.
    private static func webSignal(_ windows: [WindowTitle]) -> TeamsMeetingSignal {
        let teams = windows.filter { $0.title.contains(teamsTitleMarker) }
        let others = windows.filter { !$0.title.contains(teamsTitleMarker) }
        guard !teams.isEmpty, !others.contains(where: { isOtherCall($0.title) }) else { return .none }
        if let title = meetingTitle(teams) { return TeamsMeetingSignal(inMeeting: true, title: title) }
        return TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
    }

    private static func isOtherCall(_ title: String) -> Bool {
        otherCallTitlePrefixes.contains { title.hasPrefix($0) } || title.hasSuffix(" - Zoom")
    }

    /// Whether Teams (or, when included, a browser) uses audio input: only then are window titles
    /// worth reading.
    static func mayBeInMeeting(_ processes: [AudioProcessState], includeWeb: Bool) -> Bool {
        processes.contains {
            $0.isRunningInput && (matches($0.bundleID, teamsBundlePrefixes)
                || (includeWeb && matches($0.bundleID, browserBundlePrefixes)))
        }
    }

    /// The first window title that names a meeting, without the " | Microsoft Teams" suffix.
    static func meetingTitle(_ windows: [WindowTitle]) -> String? {
        for window in windows {
            let parts = window.title
                .components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != teamsTitleMarker }
            // Unread counts come first: "(2) Chat".
            let first = parts.first?.replacingOccurrences(of: #"^\(\d+\+?\)\s*"#, with: "", options: .regularExpression)
            if let first, !first.isEmpty, first != teamsTitleMarker, !navigationTitles.contains(first) {
                return String(first.prefix(200))
            }
        }
        return nil
    }

    private static func matches(_ bundleID: String, _ prefixes: [String]) -> Bool {
        prefixes.contains { bundleID == $0 || bundleID.hasPrefix($0 + ".") }
    }
}

/// Reads the live signal: Core Audio process objects and ScreenCaptureKit window titles.
protocol TeamsMeetingProbe {
    /// `includeWeb`: also look for Teams in a web browser.
    func sample(includeWeb: Bool) async -> TeamsMeetingSignal
}

struct LiveTeamsMeetingProbe: TeamsMeetingProbe {
    func sample(includeWeb: Bool) async -> TeamsMeetingSignal {
        let processes = Self.audioProcesses()
        // Window titles are read only when what is being watched uses the microphone.
        guard TeamsMeetingDetector.mayBeInMeeting(processes, includeWeb: includeWeb) else { return .none }
        let windows = await Self.windowTitles()
        var signal = TeamsMeetingDetector.signal(processes: processes, windows: windows, includeWeb: includeWeb)
        signal.micActive = true
        return signal
    }

    static func audioProcesses() -> [AudioProcessState] {
        guard #available(macOS 14.2, *) else { return [] }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            guard let bundleID = bundleID(of: object) else { return nil }
            return AudioProcessState(bundleID: bundleID, isRunningInput: isRunningInput(object))
        }
    }

    @available(macOS 14.2, *)
    private static func bundleID(of object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyBundleID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr,
              let string = value?.takeRetainedValue() as String?, !string.isEmpty
        else { return nil }
        return string
    }

    @available(macOS 14.2, *)
    private static func isRunningInput(_ object: AudioObjectID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioProcessPropertyIsRunningInput,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &running) == noErr && running != 0
    }

    static func windowTitles() async -> [WindowTitle] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        else { return [] }
        // On-screen windows first, so a hidden pop-out never names the meeting.
        let windows = content.windows.sorted { $0.isOnScreen && !$1.isOnScreen }
        return windows.compactMap { window in
            guard let bundleID = window.owningApplication?.bundleIdentifier, let title = window.title,
                  !title.isEmpty
            else { return nil }
            return WindowTitle(bundleID: bundleID, title: title)
        }
    }
}
