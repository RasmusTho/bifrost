import SwiftUI

/// Owns the meeting listener and its once-a-second tick for the app's lifetime.
@MainActor
final class MeetingListenerHost: ObservableObject {
    let listener: MeetingListener?
    let startupError: String?

    init(listener: MeetingListener? = nil, startupError: String? = nil) {
        if listener == nil, startupError == nil {
            let (live, error) = MeetingListenerFactory.live()
            self.listener = live
            self.startupError = error
        } else {
            self.listener = listener
            self.startupError = startupError
        }
    }

    /// How to start or stop a meeting from any app, or why the shortcut is unavailable.
    @Published private(set) var hotkeyNote = ""
    private var pill: MeetingPillController?
    private var hotkey: MeetingGlobalHotkey?
    private var loop: Task<Void, Never>?
    /// Starts and stops captures with Teams meetings; nil until `start()`.
    @Published private(set) var teams: TeamsAutoStarter?

    /// Starts the tick loop, the pill and the hotkey once, for the app's lifetime: closing a window
    /// does not stop them while a meeting can still be recording.
    func start() {
        guard loop == nil, let listener else { return }
        pill = MeetingPillController(listener: listener)
        let hotkey = MeetingGlobalHotkey { Task { await MeetingHotkeyAction.perform(on: listener) } }
        let shortcut = MeetingHotkeyShortcut.stored()
        hotkeyNote = hotkey.register(shortcut)
            ? "Press \(shortcut.displayName) in any app to start or stop a meeting."
            : "Another app already uses \(shortcut.displayName); start meetings here instead."
        self.hotkey = hotkey
        let teams = TeamsAutoStarter(listener: listener)
        teams.start()
        self.teams = teams
        loop = Task { @MainActor in
            await listener.refreshNotice()
            while !Task.isCancelled {
                await listener.tick()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
}

/// Meeting capture controls: the one-time notice, start, pause, resume and stop.
struct MeetingListenerView: View {
    @ObservedObject var host: MeetingListenerHost

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Meeting capture").font(.headline)
            if let listener = host.listener {
                MeetingListenerControls(listener: listener)
                Text(host.hotkeyNote).font(.caption).foregroundStyle(.secondary)
                if let teams = host.teams {
                    if #available(macOS 14.2, *) {
                        TeamsAutoStartToggle(teams: teams)
                    } else {
                        Text("Recording Teams meetings automatically needs macOS 14.2 or later.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(host.startupError ?? "Meeting capture is unavailable.")
                    .foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .accessibilityIdentifier("MeetingCapture")
    }
}

private struct MeetingListenerControls: View {
    @ObservedObject var listener: MeetingListener
    @State private var language = "sv"
    @State private var title = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(stateText).accessibilityIdentifier("MeetingCaptureState")
            if listener.phase == .needsNotice || listener.notice?.acknowledged == false {
                noticeSection
            }
            HStack {
                switch listener.phase {
                case .recording, .recovering:
                    Button("Pause") { listener.pause() }
                    Button("Stop") { listener.stop() }
                case .paused:
                    Button("Resume") { listener.resume() }
                    Button("Stop") { listener.stop() }
                case .finishing:
                    EmptyView()
                default:
                    TextField("Title (optional)", text: $title).frame(maxWidth: 240)
                    Button("Start meeting") {
                        Task { await listener.start(title: title) }
                        title = ""
                    }
                    .disabled(listener.notice?.acknowledged != true)
                }
            }
            if listener.pendingItems > 0 {
                Text("\(listener.pendingItems) items waiting for the hub.").foregroundStyle(.secondary)
            }
            if let problem = listener.captureProblem {
                Text(problem).foregroundStyle(.orange)
            }
            keptSection
            if let problem = listener.lastHubProblem {
                Text(problem).foregroundStyle(.orange)
            }
        }
    }

    /// Audio that is only on this Mac, and what became of audio that could not be kept or read.
    @ViewBuilder private var keptSection: some View {
        if !listener.keptMeetings.isEmpty {
            let size = ByteCountFormatter.string(fromByteCount: Int64(listener.keptBytes), countStyle: .file)
            Text(
                "Audio of \(listener.keptMeetings.count) meeting(s) (\(size)) is kept on this Mac "
                    + "until the hub saves the whole transcript."
            )
                .foregroundStyle(.secondary)
        }
        if !listener.incompleteMeetings.isEmpty {
            Text("The transcript of \(listener.incompleteMeetings.count) of them was saved without all audio.")
                .foregroundStyle(.orange)
        }
        if listener.droppedMeetings > 0 {
            Text("The oldest kept audio (\(listener.droppedMeetings) meeting(s)) was removed to make room.")
                .foregroundStyle(.orange)
        }
        if listener.unreadableItems > 0 {
            Text("\(listener.unreadableItems) buffered item(s) could not be read and were set aside.")
                .foregroundStyle(.orange)
        }
    }

    private var noticeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Notice language", selection: $language) {
                Text("Svenska").tag("sv")
                Text("English").tag("en")
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 240)
            Text(listener.notice?.texts[language]?.text ?? "Loading the notice…")
                .fixedSize(horizontal: false, vertical: true)
            Button("I inform the participants of this notice") {
                Task { await listener.acknowledge(language: language) }
            }
            .disabled(listener.notice?.texts[language] == nil)
            Text("Asked once on this Mac.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var stateText: String {
        switch listener.phase {
        case .idle: "No meeting running."
        case .needsNotice: "Acknowledge the participant notice to start."
        case .recording: "Recording the microphone and meeting audio."
        case .recovering: "The microphone stopped. Starting it again…"
        case .paused: "Paused. Nothing is recorded."
        case .finishing: "Stopped. Sending the rest to the hub…"
        case let .failed(reason): "Not recording: \(reason)"
        }
    }
}

/// The setting that turns Teams auto-start on or off (on by default).
private struct TeamsAutoStartToggle: View {
    @ObservedObject var teams: TeamsAutoStarter

    var body: some View {
        Toggle("Record Teams meetings automatically", isOn: $teams.enabled)
            .accessibilityIdentifier("TeamsAutoStart")
        Toggle("Also record Teams in a web browser", isOn: $teams.includeWeb)
            .disabled(!teams.enabled)
            .accessibilityIdentifier("TeamsAutoStartWeb")
        Text("Another call in the same browser can be mistaken for a Teams meeting and recorded.")
            .font(.caption).foregroundStyle(.secondary)
    }
}
