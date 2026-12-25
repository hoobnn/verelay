import Carbon.HIToolbox
import Foundation

/// The system-wide key that, while held, puts our own voice on the call
/// instead of its translation. See `SubtitleModel.setHoldsOriginal`.
///
/// A short list rather than a recorder: each of these is free in macOS and
/// can be held with one hand.
enum HoldShortcut: String, CaseIterable, Identifiable {
    case controlOptionO
    case controlShiftSpace
    case f13
    case off

    var id: String { rawValue }

    /// Key caps, which read the same in every language. Nil when off.
    var symbols: String? {
        switch self {
        case .controlOptionO: "⌃⌥O"
        case .controlShiftSpace: "⌃⇧Space"
        case .f13: "F13"
        case .off: nil
        }
    }

    var label: String { symbols ?? t("audio.holdOriginal.shortcut.off") }

    fileprivate var keyCode: Int? {
        switch self {
        case .controlOptionO: kVK_ANSI_O
        case .controlShiftSpace: kVK_Space
        case .f13: kVK_F13
        case .off: nil
        }
    }

    fileprivate var modifiers: Int {
        switch self {
        case .controlOptionO: controlKey | optionKey
        case .controlShiftSpace: controlKey | shiftKey
        case .f13, .off: 0
        }
    }
}

/// Reports a system-wide key going down and coming back up.
///
/// Carbon's hot keys are still the only API that does this without asking
/// for Accessibility or Input Monitoring, and the app in front during a call
/// is the call app, not this one.
final class HoldHotKey {
    private var onChange: ((Bool) -> Void)?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Replaces whatever was registered. False when the system refused.
    @discardableResult
    func register(_ shortcut: HoldShortcut, onChange: @escaping (Bool) -> Void) -> Bool {
        unregister()
        guard let keyCode = shortcut.keyCode else { return true }
        self.onChange = onChange
        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        // Unretained: `deinit` removes the handler before the pointer dies.
        let installed = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let isDown = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            let owner = Unmanaged<HoldHotKey>.fromOpaque(context).takeUnretainedValue()
            // Carbon delivers application events on the main thread.
            MainActor.assumeIsolated { owner.onChange?(isDown) }
            return noErr
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        let registered = installed == noErr ? RegisterEventHotKey(
            UInt32(keyCode), UInt32(shortcut.modifiers),
            EventHotKeyID(signature: 0x5652_4C59, id: 1), // "VRLY"
            GetApplicationEventTarget(), 0, &hotKey
        ) : installed
        guard registered == noErr else {
            BridgeLog.audio.error("hold shortcut \(shortcut.rawValue) not registered (\(registered))")
            unregister()
            return false
        }
        return true
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        if let handler { RemoveEventHandler(handler) }
        hotKey = nil
        handler = nil
        onChange = nil
    }

    isolated deinit { unregister() }
}
