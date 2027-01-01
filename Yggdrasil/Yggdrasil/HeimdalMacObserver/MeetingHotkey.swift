import Carbon.HIToolbox
import Foundation

/// What the meeting hotkey does in each listener phase: start without a form, or stop.
enum MeetingHotkeyAction: Equatable {
    case start
    case stop
    case none

    static func on(_ phase: MeetingListenerPhase) -> MeetingHotkeyAction {
        switch phase {
        case .idle, .needsNotice, .failed: .start
        case .recording, .recovering, .paused: .stop
        case .finishing: .none
        }
    }

    /// Runs the action on the listener. A start has no form: title and agenda are edited later.
    @MainActor
    static func perform(on listener: MeetingListener) async {
        switch on(listener.phase) {
        case .start: await listener.start(source: "manual", title: "")
        case .stop: listener.stop()
        case .none: break
        }
    }
}

/// The hotkey's key and modifiers (Carbon codes), kept in user defaults.
struct MeetingHotkeyShortcut: Codable, Equatable {
    var keyCode: UInt32
    var modifiers: UInt32

    /// ⌃⌥M.
    static let standard = MeetingHotkeyShortcut(
        keyCode: UInt32(kVK_ANSI_M), modifiers: UInt32(controlKey | optionKey)
    )
    static let defaultsKey = "HeimdalMeetingHotkey"

    /// The standard shortcut by its symbols; a custom one by its codes.
    var displayName: String {
        self == .standard ? "⌃⌥M" : "your meeting shortcut"
    }

    static func stored(in defaults: UserDefaults = .standard) -> MeetingHotkeyShortcut {
        guard let data = defaults.data(forKey: defaultsKey),
              let shortcut = try? JSONDecoder().decode(MeetingHotkeyShortcut.self, from: data)
        else { return .standard }
        return shortcut
    }

    func store(in defaults: UserDefaults = .standard) {
        defaults.set(try? JSONEncoder().encode(self), forKey: Self.defaultsKey)
    }
}

/// A system-wide hotkey (Carbon `RegisterEventHotKey`, which needs no accessibility permission).
/// The listener host keeps one for the app's lifetime, so the handler's context stays valid.
@MainActor
final class MeetingGlobalHotkey {
    private let action: @MainActor () -> Void
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(action: @escaping @MainActor () -> Void) {
        self.action = action
    }

    /// Registers the shortcut; false when another app already owns it.
    @discardableResult
    func register(_ shortcut: MeetingHotkeyShortcut) -> Bool {
        unregister()
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let context = Unmanaged.passUnretained(self).toOpaque()
        let installed = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, event, context in
                guard let context, let event else { return noErr }
                var pressed = EventHotKeyID()
                let read = GetEventParameter(
                    event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                    nil, MemoryLayout<EventHotKeyID>.size, nil, &pressed
                )
                guard read == noErr, pressed.signature == MeetingGlobalHotkey.signature else {
                    return OSStatus(eventNotHandledErr)
                }
                let hotkey = Unmanaged<MeetingGlobalHotkey>.fromOpaque(context).takeUnretainedValue()
                Task { @MainActor in hotkey.action() }
                return noErr
            },
            1, &spec, context, &handler
        )
        guard installed == noErr else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: 1)
        let status = RegisterEventHotKey(
            shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &hotKey
        )
        guard status == noErr else {
            unregister()
            return false
        }
        return true
    }

    /// "HDMM": only this hotkey's presses are handled here.
    nonisolated static let signature = OSType(0x4844_4D4D)

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
    }
}
