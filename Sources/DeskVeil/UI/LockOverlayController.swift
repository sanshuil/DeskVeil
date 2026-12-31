import AppKit
import SwiftUI

final class LockOverlayWindow: NSPanel {
    var onBecomeKey: (() -> Void)?
    var onReturnWithoutPassword: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func becomeKey() {
        super.becomeKey()
        onBecomeKey?()
    }

    override func keyDown(with event: NSEvent) {
        // Return (36) or Numpad Enter (76) when no password field is active
        if event.keyCode == 36 || event.keyCode == 76, let onReturnWithoutPassword {
            onReturnWithoutPassword()
            return
        }
        super.keyDown(with: event)
    }
}

@MainActor
final class LockOverlayController {
    private unowned let appState: AppState
    private var windows: [LockOverlayWindow] = []
    private weak var primaryWindow: LockOverlayWindow?
    private var lastAppliedBlurRadius: Int32?
    private var lastScreenFrames: [CGRect] = []
    private var focusWorkItems: [DispatchWorkItem] = []
    private nonisolated(unsafe) var screenRebuildWorkItem: DispatchWorkItem?
    private nonisolated(unsafe) var screenObserver: NSObjectProtocol?

    init(appState: AppState) {
        self.appState = appState
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.scheduleScreenRebuild()
            }
        }
    }

    func showLockScreens() {
        rebuildWindows()
        focusUnlockField()
        // MenuBarExtra popover dismissal or Spaces transitions can momentarily steal focus
        // right after locking; re-verify focus on the next ticks so the caret is guaranteed
        // to land in the password field.
        scheduleFocusRetry(after: 0.05)
        scheduleFocusRetry(after: 0.18)
    }

    func hideLockScreens() {
        cancelFocusRetries()
        screenRebuildWorkItem?.cancel()
        screenRebuildWorkItem = nil
        for window in windows {
            NativeWindowBlur.apply(to: window, radius: 0)
            window.onBecomeKey = nil
            window.onReturnWithoutPassword = nil
            window.orderOut(nil)
            window.close()
        }
        windows.removeAll()
        primaryWindow = nil
        lastAppliedBlurRadius = nil
        lastScreenFrames.removeAll()
    }

    func focusUnlockField() {
        guard appState.isLocked else { return }
        NSApp.activate(ignoringOtherApps: true)
        guard let target = primaryWindow ?? windows.first else { return }
        target.makeKeyAndOrderFront(nil)
        focusPasswordTextField(in: target)
    }

    func updateBackdropBlur(force: Bool = false) {
        let theme = appState.settings.selectedTheme
        let intensity = appState.settings.intensity(for: theme)
        let radius: Int32
        switch theme {
        case .frostedGlass:
            radius = NativeWindowBlur.blurRadius(forFrostedIntensity: intensity)
        case .pureTransparent:
            radius = 0
        default:
            // Slight subtle compositor blur behind translucent wallpapers if opacity < 1
            radius = intensity < 0.98 ? Int32(((1.0 - intensity) * 28.0).rounded()) : 0
        }

        guard force || radius != lastAppliedBlurRadius else { return }
        lastAppliedBlurRadius = radius

        for window in windows {
            NativeWindowBlur.apply(to: window, radius: radius)
        }
    }

    private func scheduleScreenRebuild() {
        guard appState.isLocked else { return }
        screenRebuildWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.appState.isLocked else { return }
                let currentFrames = NSScreen.screens.map(\.frame)
                guard currentFrames != self.lastScreenFrames || self.windows.count != currentFrames.count else {
                    return
                }
                self.rebuildWindows()
                self.focusUnlockField()
            }
        }
        screenRebuildWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: item)
    }

    private func rebuildWindows() {
        hideLockScreens()
        let screens = NSScreen.screens
        let primaryScreen = NSScreen.main ?? screens.first
        lastScreenFrames = screens.map(\.frame)

        for screen in screens {
            let isPrimary = (screen == primaryScreen)
            let window = LockOverlayWindow(
                contentRect: screen.frame,
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.setFrame(screen.frame, display: true)
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.screenSaverWindow)))
            window.collectionBehavior = [
                .canJoinAllSpaces,
                .fullScreenAuxiliary,
                .stationary,
                .ignoresCycle
            ]
            window.ignoresMouseEvents = false
            window.hidesOnDeactivate = false

            if isPrimary {
                window.onBecomeKey = { [weak self, weak window] in
                    guard let self, let window else { return }
                    self.focusPasswordTextField(in: window)
                }
                window.onReturnWithoutPassword = { [weak self] in
                    guard let self, self.appState.isLocked, !self.appState.hasPassword else { return }
                    self.appState.performUnlock()
                }
                primaryWindow = window
            }

            let rootView = LockOverlayView(appState: appState, isPrimaryScreen: isPrimary)
            window.contentView = NSHostingView(rootView: rootView)
            window.orderFrontRegardless()
            windows.append(window)
        }
        updateBackdropBlur(force: true)
    }

    private func scheduleFocusRetry(after delay: TimeInterval) {
        let item = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.appState.isLocked else { return }
                guard let target = self.primaryWindow ?? self.windows.first else { return }
                if !target.isKeyWindow || !self.isPasswordFieldFirstResponder(in: target) {
                    NSApp.activate(ignoringOtherApps: true)
                    target.makeKeyAndOrderFront(nil)
                    self.focusPasswordTextField(in: target)
                }
            }
        }
        focusWorkItems.append(item)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelFocusRetries() {
        for item in focusWorkItems {
            item.cancel()
        }
        focusWorkItems.removeAll()
    }

    private func isPasswordFieldFirstResponder(in window: NSWindow) -> Bool {
        guard let responder = window.firstResponder else { return false }
        if responder is NSSecureTextField { return true }
        if let textView = responder as? NSTextView,
           textView.delegate is NSSecureTextField {
            return true
        }
        return false
    }

    private func focusPasswordTextField(in window: NSWindow) {
        guard appState.hasPassword else { return }
        guard let contentView = window.contentView,
              let field = findSecureTextField(in: contentView) else {
            return
        }
        if window.firstResponder !== field.currentEditor() && window.firstResponder !== field {
            window.makeFirstResponder(field)
        }
        if let editor = field.currentEditor() as? NSTextView {
            editor.insertionPointColor = .white
        }
    }

    private func findSecureTextField(in view: NSView) -> NSSecureTextField? {
        if let field = view as? NSSecureTextField {
            return field
        }
        for subview in view.subviews {
            if let found = findSecureTextField(in: subview) {
                return found
            }
        }
        return nil
    }

    deinit {
        screenRebuildWorkItem?.cancel()
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}
