import AppKit
import Combine
import SwiftUI

/// What the floating pill shows for the listener's effective capture state.
struct MeetingPillModel: Equatable {
    enum Status: Equatable {
        case recording
        case paused
        /// Capturing (or paused) while the hub is unreachable: audio is kept on this Mac.
        case buffering
    }

    let visible: Bool
    let status: Status?
    let elapsed: String
    let canPause: Bool
    let canResume: Bool
    let canStop: Bool

    static let hidden = MeetingPillModel(
        visible: false, status: nil, elapsed: "", canPause: false, canResume: false, canStop: false
    )

    /// The pill is shown only while a meeting is recording or paused.
    static func make(
        phase: MeetingListenerPhase,
        startedAt: Double?,
        now: Double,
        pendingItems: Int,
        hubProblem: String?
    ) -> MeetingPillModel {
        let recording = phase == .recording
        guard recording || phase == .paused else { return .hidden }
        let buffering = hubProblem != nil && pendingItems > 0
        let status: Status = buffering ? .buffering : (recording ? .recording : .paused)
        return MeetingPillModel(
            visible: true,
            status: status,
            elapsed: formatElapsed(startedAt.map { max(0, now - $0) } ?? 0),
            canPause: recording,
            canResume: !recording,
            canStop: true
        )
    }

    static func formatElapsed(_ seconds: Double) -> String {
        let total = Int(seconds)
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%d:%02d", minutes, secs)
    }
}

/// A panel that never becomes key, so clicking the pill never takes focus from the meeting app.
private final class MeetingPillPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Shows the pill over all spaces while a meeting is recording or paused; hides it on stop.
@MainActor
final class MeetingPillController {
    private let listener: MeetingListener
    private var panel: NSPanel?
    private var cancellable: AnyCancellable?

    init(listener: MeetingListener) {
        self.listener = listener
        cancellable = listener.$phase
            .receive(on: RunLoop.main)
            .sink { [weak self] phase in self?.update(for: phase) }
    }

    private func update(for phase: MeetingListenerPhase) {
        if phase == .recording || phase == .paused {
            let panel = self.panel ?? makePanel()
            self.panel = panel
            panel.orderFrontRegardless()
        } else {
            panel?.orderOut(nil)
        }
    }

    private func makePanel() -> NSPanel {
        let panel = MeetingPillPanel(
            contentRect: NSRect(x: 0, y: 0, width: 250, height: 44),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isMovableByWindowBackground = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.contentView = NSHostingView(rootView: MeetingPillView(listener: listener))
        // The position the owner drags it to is remembered across launches.
        if !panel.setFrameUsingName("HeimdalMeetingPill"), let screen = NSScreen.main {
            let frame = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: frame.midX - 125, y: frame.maxY - 64))
        }
        panel.setFrameAutosaveName("HeimdalMeetingPill")
        return panel
    }
}

/// The pill: state, elapsed time, pause or resume, and stop.
struct MeetingPillView: View {
    @ObservedObject var listener: MeetingListener

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let model = MeetingPillModel.make(
                phase: listener.phase,
                startedAt: listener.startedAt,
                now: listener.now(),
                pendingItems: listener.pendingItems,
                hubProblem: listener.lastHubProblem
            )
            HStack(spacing: 10) {
                Circle().fill(color(model.status)).frame(width: 10, height: 10)
                Text(label(model.status)).font(.callout.weight(.medium))
                Text(model.elapsed).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if model.canPause {
                    Button { listener.pause() } label: { Image(systemName: "pause.fill") }
                        .help("Pause recording")
                        .accessibilityLabel("Pause recording")
                }
                if model.canResume {
                    Button { listener.resume() } label: { Image(systemName: "play.fill") }
                        .help("Resume recording")
                        .accessibilityLabel("Resume recording")
                }
                Button { listener.stop() } label: { Image(systemName: "stop.fill") }
                    .help("Stop recording")
                    .accessibilityLabel("Stop recording")
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 14)
            .frame(height: 44)
            .background(.regularMaterial, in: Capsule())
            .accessibilityIdentifier("MeetingPill")
        }
    }

    private func label(_ status: MeetingPillModel.Status?) -> String {
        switch status {
        case .recording: "Recording"
        case .paused: "Paused"
        case .buffering: "Recording · saved on this Mac"
        case nil: ""
        }
    }

    private func color(_ status: MeetingPillModel.Status?) -> Color {
        switch status {
        case .recording: .red
        case .buffering: .orange
        case .paused, nil: .secondary
        }
    }
}
