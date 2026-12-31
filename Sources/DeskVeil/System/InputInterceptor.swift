import AppKit
import ApplicationServices
import Foundation

final class InputInterceptor: @unchecked Sendable {
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let lock = NSLock()
    private var _isBlocking = false
    private var _allowedClickRects: [CGRect] = []

    var isBlocking: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _isBlocking
        }
        set {
            lock.lock()
            _isBlocking = newValue
            lock.unlock()
        }
    }

    func updateAllowedClickRects(_ rects: [CGRect]) {
        lock.lock()
        _allowedClickRects = rects
        lock.unlock()
    }

    static var isAccessibilityTrusted: Bool {
        AXIsProcessTrusted()
    }

    static func promptAccessibilityPermission() {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    func start() -> Bool {
        guard eventTap == nil else {
            isBlocking = true
            return true
        }
        guard InputInterceptor.isAccessibilityTrusted else {
            return false
        }

        let mask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.rightMouseUp.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue) |
            (1 << CGEventType.otherMouseUp.rawValue) |
            (1 << CGEventType.scrollWheel.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: { proxy, type, event, refcon in
                guard let refcon else { return Unmanaged.passUnretained(event) }
                let interceptor = Unmanaged<InputInterceptor>.fromOpaque(refcon).takeUnretainedValue()
                return interceptor.handleEvent(proxy: proxy, type: type, event: event)
            },
            userInfo: refcon
        ) else {
            return false
        }

        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        isBlocking = true
        return true
    }

    func stop() {
        isBlocking = false
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            CFMachPortInvalidate(tap)
        }
        if let source = runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            runLoopSource = nil
        }
        eventTap = nil
    }

    private static let blockedKeyCodes: Set<Int64> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, // F1-F12
        160, 131 // Mission Control / Launchpad
    ]

    private func handleEvent(
        proxy: CGEventTapProxy,
        type: CGEventType,
        event: CGEvent
    ) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard isBlocking else {
            return Unmanaged.passUnretained(event)
        }

        // Keyboard events: block all Command / Control / Option system shortcuts,
        // while allowing plain character input, Backspace, Return, Escape into our lock overlay password field.
        if type == .keyDown || type == .keyUp {
            let flags = event.flags
            let hasSystemModifier = flags.contains(.maskCommand)
                || flags.contains(.maskControl)
                || flags.contains(.maskAlternate)
            if hasSystemModifier {
                return nil
            }
            // Block function keys (Mission Control, Spotlight, Launchpad, etc.)
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            if Self.blockedKeyCodes.contains(keyCode) {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .flagsChanged {
            return Unmanaged.passUnretained(event)
        }

        // Scroll & right/other clicks are always blocked while locked
        if type == .scrollWheel || type == .rightMouseDown || type == .rightMouseUp
            || type == .otherMouseDown || type == .otherMouseUp {
            return nil
        }

        // Left mouse clicks: only allow inside the interactive unlock/toolbar regions if registered,
        // otherwise allow left clicks only when DeskVeil itself is active (so underlying apps never receive clicks).
        if type == .leftMouseDown || type == .leftMouseUp {
            lock.lock()
            let rects = _allowedClickRects
            lock.unlock()
            if !rects.isEmpty {
                let loc = event.location
                let insideAllowed = rects.contains { $0.contains(loc) }
                return insideAllowed ? Unmanaged.passUnretained(event) : nil
            }
            // Only let left clicks through while DeskVeil itself is the active app so
            // clicks cannot leak into underlying windows if another window steals focus.
            return NSRunningApplication.current.isActive ? Unmanaged.passUnretained(event) : nil
        }

        return nil
    }

    deinit {
        stop()
    }
}
