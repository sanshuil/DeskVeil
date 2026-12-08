import Carbon
import Foundation

@MainActor
final class GlobalHotkeyManager {
    private nonisolated(unsafe) var hotKeyRef: EventHotKeyRef?
    private nonisolated(unsafe) var eventHandlerRef: EventHandlerRef?
    private var onTrigger: (() -> Void)?

    private static weak var sharedInstance: GlobalHotkeyManager?

    func register(keyCode: UInt32, modifiers: UInt32, handler: @escaping () -> Void) {
        unregister()
        self.onTrigger = handler
        GlobalHotkeyManager.sharedInstance = self

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let callback: EventHandlerUPP = { _, _, _ in
            Task { @MainActor in
                GlobalHotkeyManager.sharedInstance?.onTrigger?()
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

        let hotKeyID = EventHotKeyID(signature: OSType(0x44564C4B), id: 1) // 'DVLK'
        RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
    }

    func unregister() {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
            hotKeyRef = nil
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }

    static func describeHotkey(keyCode: UInt32, modifiers: UInt32) -> String {
        hotkeyTokens(keyCode: keyCode, modifiers: modifiers).joined()
    }

    static func hotkeyTokens(keyCode: UInt32, modifiers: UInt32) -> [String] {
        var tokens: [String] = []
        if (modifiers & UInt32(controlKey)) != 0 { tokens.append("⌃") }
        if (modifiers & UInt32(optionKey)) != 0 { tokens.append("⌥") }
        if (modifiers & UInt32(shiftKey)) != 0 { tokens.append("⇧") }
        if (modifiers & UInt32(cmdKey)) != 0 { tokens.append("⌘") }
        tokens.append(keyCodeToString(keyCode))
        return tokens
    }

    private static func keyCodeToString(_ keyCode: UInt32) -> String {
        let map: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 25: "9", 26: "7", 28: "8", 29: "0", 31: "O", 32: "U",
            34: "I", 35: "P", 37: "L", 38: "J", 40: "K", 45: "N", 46: "M",
            49: "Space"
        ]
        return map[keyCode] ?? "Key(\(keyCode))"
    }

    deinit {
        if let ref = hotKeyRef {
            UnregisterEventHotKey(ref)
        }
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
        }
    }
}
