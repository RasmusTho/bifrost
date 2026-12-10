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
/// - Teams on the web counts when the browser uses audio input and has a Microsoft Teams window
///   that names a meeting (a Teams chat tab beside another call is not a Teams meeting).
enum TeamsMeetingDetector {
    static let teamsBundlePrefixes = ["com.microsoft.teams2", "com.microsoft.teams"]
    static let browserBundlePrefixes = [
        "com.google.Chrome", "com.microsoft.edgemac", "com.apple.Safari",
        "org.mozilla.firefox", "company.thebrowser.Browser", "com.brave.Browser"
    ]
    static let teamsTitleMarker = "Microsoft Teams"
    /// Browser windows of other call services: while one is open, Teams never sustains a meeting.
    static let otherCallTitleMarkers = ["Meet - ", "Google Meet", "Zoom", "Webex", "Whereby", "Jitsi"]
    /// Teams' own navigation windows, never a meeting's name.
    static let navigationTitles: Set<String> = [
        "Chat", "Activity", "Calendar", "Teams", "Calls", "Files", "Microsoft Teams"
    ]

    static func signal(processes: [AudioProcessState], windows: [WindowTitle]) -> TeamsMeetingSignal {
        let inputs = processes.filter(\.isRunningInput).map(\.bundleID)
        let appInput = inputs.contains { matches($0, teamsBundlePrefixes) }
        let browserInput = inputs.contains { matches($0, browserBundlePrefixes) }
        let appWindows = windows.filter { matches($0.bundleID, teamsBundlePrefixes) }
        let webWindows = windows.filter {
            matches($0.bundleID, browserBundlePrefixes) && $0.title.contains(teamsTitleMarker)
        }
        if appInput {
            return TeamsMeetingSignal(inMeeting: true, title: meetingTitle(appWindows))
        }
        if browserInput, let title = meetingTitle(webWindows) {
            return TeamsMeetingSignal(inMeeting: true, title: title)
        }
        let otherCall = windows.contains { window in
            matches(window.bundleID, browserBundlePrefixes)
                && !window.title.contains(teamsTitleMarker)
                && otherCallTitleMarkers.contains { window.title.contains($0) }
        }
        if browserInput, !webWindows.isEmpty, !otherCall {
            return TeamsMeetingSignal(inMeeting: false, title: nil, sustains: true)
        }
        return .none
    }

    /// Whether Teams or a browser uses audio input: only then are window titles worth reading.
    static func mayBeInMeeting(_ processes: [AudioProcessState]) -> Bool {
        processes.contains {
            $0.isRunningInput
                && (matches($0.bundleID, teamsBundlePrefixes) || matches($0.bundleID, browserBundlePrefixes))
        }
    }

    /// The first window title that names a meeting, without the " | Microsoft Teams" suffix.
    static func meetingTitle(_ windows: [WindowTitle]) -> String? {
        for window in windows {
            let parts = window.title
                .components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && $0 != teamsTitleMarker }
            if let first = parts.first, !navigationTitles.contains(first) {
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
    func sample() async -> TeamsMeetingSignal
}

struct LiveTeamsMeetingProbe: TeamsMeetingProbe {
    func sample() async -> TeamsMeetingSignal {
        let processes = Self.audioProcesses()
        // Window titles are read only when Teams or a browser is using the microphone.
        guard TeamsMeetingDetector.mayBeInMeeting(processes) else { return .none }
        let windows = await Self.windowTitles()
        var signal = TeamsMeetingDetector.signal(processes: processes, windows: windows)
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
