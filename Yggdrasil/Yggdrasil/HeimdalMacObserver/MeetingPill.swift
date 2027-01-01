import AppKit
import Combine
import SwiftUI

/// What the floating pill shows for the listener's effective capture state.
struct MeetingPillModel: Equatable {
    enum Status: Equatable {
        case recording
        /// The microphone is being started again.
        case recovering
        case paused
    }

    let visible: Bool
    let status: Status?
    /// The hub is not taking audio right now: it is kept on this Mac until it does.
    let buffering: Bool
    /// The other participants' audio is missing right now.
    var microphoneOnly = false
    let elapsed: String
    let canPause: Bool
    let canResume: Bool
    let canStop: Bool

    static let hidden = MeetingPillModel(
        visible: false, status: nil, buffering: false, elapsed: "", canPause: false, canResume: false,
        canStop: false
    )

    /// The pill is shown only while a meeting is recording or paused.
    static func make(
        phase: MeetingListenerPhase,
        startedAt: Double?,
        now: Double,
        pendingItems: Int,
        hubProblem: String?,
        captureProblem: String? = nil
    ) -> MeetingPillModel {
        let recording = phase.isCapturing
        guard recording || phase == .paused else { return .hidden }
        return MeetingPillModel(
            visible: true,
            status: phase == .recovering ? .recovering : recording ? .recording : .paused,
            buffering: hubProblem != nil && pendingItems > 0,
            microphoneOnly: recording && captureProblem != nil,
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

/// Takes the first click although its panel is never key, so pause and stop work on one click.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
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
        if phase.isCapturing || phase == .paused {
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
        panel.contentView = FirstClickHostingView(rootView: MeetingPillView(listener: listener))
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
                hubProblem: listener.lastHubProblem,
                captureProblem: listener.captureProblem
            )
            HStack(spacing: 10) {
                Circle().fill(color(model)).frame(width: 10, height: 10)
                Text(label(model)).font(.callout.weight(.medium))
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

    private func label(_ model: MeetingPillModel) -> String {
        if model.status == .recovering { return "Reconnecting microphone…" }
        let state = model.status == .recording ? "Recording" : "Paused"
        if model.microphoneOnly { return "\(state) · mic only" }
        return model.buffering ? "\(state) · saved on this Mac" : state
    }

    private func color(_ model: MeetingPillModel) -> Color {
        if model.status == .recovering { return .orange }
        guard model.status == .recording else { return .secondary }
        return model.buffering || model.microphoneOnly ? .orange : .red
    }
}
