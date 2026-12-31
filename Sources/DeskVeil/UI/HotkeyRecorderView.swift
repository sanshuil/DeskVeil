import AppKit
import Carbon
import SwiftUI

/// Native macOS keyboard shortcut cap group (e.g. [⇧] [⌘] [L]).
struct HotkeyCapGroup: View {
    let keyCode: UInt32
    let modifiers: UInt32
    var foreground: Color = .primary
    var background: Color = Color.primary.opacity(0.08)
    var border: Color = Color.primary.opacity(0.16)

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(GlobalHotkeyManager.hotkeyTokens(keyCode: keyCode, modifiers: modifiers).enumerated()), id: \.offset) { _, token in
                Text(token)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(foreground)
                    .frame(minWidth: 21, minHeight: 21)
                    .padding(.horizontal, token.count > 1 ? 5 : 0)
                    .background(background, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .stroke(border, lineWidth: 0.75)
                    )
            }
        }
    }
}

@MainActor
private final class HotkeyRecorderState: ObservableObject {
    @Published var isRecording: Bool = false
    nonisolated(unsafe) var monitor: Any?

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }
}

struct HotkeyRecorderButton: View {
    let keyCode: UInt32
    let modifiers: UInt32
    let onRecorded: (UInt32, UInt32) -> Void

    @StateObject private var state = HotkeyRecorderState()

    var body: some View {
        Button {
            if state.isRecording {
                stopRecording()
            } else {
                startRecording()
            }
        } label: {
            HStack(spacing: 8) {
                if state.isRecording {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 7, height: 7)
                    Text("请按下组合键（含 ⌘ / ⌃ / ⌥）…")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.primary)
                } else {
                    HotkeyCapGroup(keyCode: keyCode, modifiers: modifiers)
                    Text("点击修改")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                state.isRecording ? Color.accentColor.opacity(0.14) : Color(nsColor: .controlBackgroundColor),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(
                        state.isRecording ? Color.accentColor : Color.primary.opacity(0.14),
                        lineWidth: state.isRecording ? 1.2 : 0.75
                    )
            )
        }
        .buttonStyle(.plain)
        .onDisappear {
            stopRecording()
        }
    }

    private func startRecording() {
        stopRecording()
        state.isRecording = true
        state.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Escape cancels recording
            if event.keyCode == 53 {
                stopRecording()
                return nil
            }
            let carbonMods = carbonModifiers(from: event.modifierFlags)
            // Require at least one primary modifier key (⌘ / ⌃ / ⌥); reject Shift-only shortcuts
            let requiredPrimaryMods = UInt32(cmdKey | optionKey | controlKey)
            guard (carbonMods & requiredPrimaryMods) != 0 else {
                return nil
            }
            let code = UInt32(event.keyCode)
            stopRecording()
            onRecorded(code, carbonMods)
            return nil
        }
    }

    private func stopRecording() {
        state.isRecording = false
        if let monitor = state.monitor {
            NSEvent.removeMonitor(monitor)
            state.monitor = nil
        }
    }

    private func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.command) { result |= UInt32(cmdKey) }
        if flags.contains(.shift) { result |= UInt32(shiftKey) }
        if flags.contains(.option) { result |= UInt32(optionKey) }
        if flags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }
}
