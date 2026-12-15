import Carbon.HIToolbox
import AppKit

enum QuickAccessKey: String, CaseIterable, Identifiable {
    case controlOptionN, controlCommandN, optionShiftSpace, disabled
    var id: String { rawValue }

    var title: String {
        switch self {
        case .controlOptionN: return "⌃⌥N"
        case .controlCommandN: return "⌃⌘N"
        case .optionShiftSpace: return "⌥⇧Пробел"
        case .disabled: return "Выключено"
        }
    }

    var chord: (key: UInt32, modifiers: UInt32)? {
        switch self {
        case .controlOptionN: return (UInt32(kVK_ANSI_N), UInt32(controlKey | optionKey))
        case .controlCommandN: return (UInt32(kVK_ANSI_N), UInt32(controlKey | cmdKey))
        case .optionShiftSpace: return (UInt32(kVK_Space), UInt32(optionKey | shiftKey))
        case .disabled: return nil
        }
    }
}

/// Register only the chosen chord. Carbon delivers a hot-key event even when another app
/// is frontmost. Using the release event prevents key repeat from toggling the panel.
@MainActor
final class GlobalShortcut {
    static let shared = GlobalShortcut()
    private static let signature: OSType = 0x4E4F4253 // NOBS
    private var handler: EventHandlerRef?
    private var registration: EventHotKeyRef?
    private var generation: UInt32 = 0
    private var action: (() -> Void)?

    private init() {}

    func configure(_ key: QuickAccessKey, action: @escaping () -> Void) -> Bool {
        stop()
        guard let chord = key.chord else { return true }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var received = EventHotKeyID()
            guard let event, GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &received
            ) == noErr, received.signature == GlobalShortcut.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let id = received.id
            DispatchQueue.main.async {
                let shortcut = GlobalShortcut.shared
                if shortcut.generation == id { shortcut.action?() }
            }
            return noErr
        }, 1, &type, nil, &handler)
        guard status == noErr else { return false }
        let id = EventHotKeyID(signature: Self.signature, id: generation)
        guard RegisterEventHotKey(chord.key, chord.modifiers, id, GetApplicationEventTarget(), 0, &registration) == noErr else {
            stop()
            return false
        }
        self.action = action
        return true
    }

    func stop() {
        generation &+= 1
        action = nil
        if let registration { UnregisterEventHotKey(registration) }
        if let handler { RemoveEventHandler(handler) }
        registration = nil
        handler = nil
    }
}
