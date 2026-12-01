import Carbon
import Foundation

/// Registers global keyboard shortcuts via Carbon RegisterEventHotKey (requires ZERO Accessibility permissions!).
/// - ⌘⇧S: Toggle Snow Play Mode
/// - ⌘⇧P: Pause / Resume snowfall
/// - ⌘⇧C: Melt / Clear snow
@MainActor
final class GlobalHotkeyManager {
    enum Action: UInt32 {
        case togglePlayMode = 1
        case togglePause = 2
        case meltSnow = 3
        case placeSnowplow = 4
    }

    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let onAction: (Action) -> Void

    private static weak var sharedInstance: GlobalHotkeyManager?

    init(onAction: @escaping (Action) -> Void) {
        self.onAction = onAction
        Self.sharedInstance = self
        installHandler()
        registerHotkeys()
    }

    deinit {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, event, _ in
            guard let event else { return noErr }
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            if status == noErr, let action = Action(rawValue: hotKeyID.id) {
                Task { @MainActor in
                    GlobalHotkeyManager.sharedInstance?.onAction(action)
                }
            }
            return noErr
        }

        InstallEventHandler(
            GetApplicationEventTarget(),
            callback,
            1,
            &eventType,
            nil,
            &eventHandlerRef
        )
    }

    private func registerHotkeys() {
        let signature: OSType = 0x534E4F57 // 'SNOW'
        let modifiers = UInt32(cmdKey | shiftKey)

        let bindings: [(Action, UInt32)] = [
            (.togglePlayMode, UInt32(kVK_ANSI_S)), // ⌘⇧S
            (.togglePause, UInt32(kVK_ANSI_P)),    // ⌘⇧P
            (.meltSnow, UInt32(kVK_ANSI_C)),       // ⌘⇧C
            (.placeSnowplow, UInt32(kVK_ANSI_T))   // ⌘⇧T
        ]

        for (action, keyCode) in bindings {
            var ref: EventHotKeyRef?
            let hkID = EventHotKeyID(signature: signature, id: action.rawValue)
            let err = RegisterEventHotKey(
                keyCode,
                modifiers,
                hkID,
                GetApplicationEventTarget(),
                0,
                &ref
            )
            if err == noErr, let ref {
                hotKeyRefs.append(ref)
            }
        }
    }
}
