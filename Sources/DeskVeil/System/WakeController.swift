import Foundation
import IOKit.pwr_mgt

public final class WakeController: @unchecked Sendable {
    public enum PowerMode: Equatable, Sendable {
        case systemDefault
        case idleAwake       // Keeps background processes running, allows display sleep
        case displayAwake    // Keeps both system and display awake
    }

    private var assertionID: IOPMAssertionID = 0
    private var currentMode: PowerMode = .systemDefault

    public init() {}

    public func acquire(_ mode: PowerMode) {
        guard mode != currentMode else { return }
        release()
        guard mode != .systemDefault else { return }

        let assertionType: CFString = (mode == .displayAwake)
            ? kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString
            : kIOPMAssertionTypePreventUserIdleSystemSleep as CFString

        let reason: CFString = (mode == .displayAwake)
            ? "DeskVeil keeping system and display awake while locked" as CFString
            : "DeskVeil keeping background tasks awake while locked" as CFString

        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            assertionType,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &id
        )
        if result == kIOReturnSuccess {
            assertionID = id
            currentMode = mode
        }
    }

    public func release() {
        if assertionID != 0 {
            IOPMAssertionRelease(assertionID)
            assertionID = 0
        }
        currentMode = .systemDefault
    }

    public var activeMode: PowerMode {
        currentMode
    }

    deinit {
        release()
    }
}
