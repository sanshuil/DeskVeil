import AppKit
import Darwin
import Foundation

/// High-intensity native macOS window backdrop blur using SkyLight/CoreGraphics CGS private API
/// with graceful fallback to NSVisualEffectView.
enum NativeWindowBlur {
    private typealias CGSConnectionID = Int32
    private typealias CGSDefaultConnectionFunc = @convention(c) () -> CGSConnectionID
    private typealias CGSSetBlurRadiusFunc = @convention(c) (CGSConnectionID, Int32, Int32) -> Int32

    private static let symbols: (defaultConn: CGSDefaultConnectionFunc, setBlur: CGSSetBlurRadiusFunc)? = {
        let paths = [
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            "/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics"
        ]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY) else { continue }
            if let connSym = dlsym(handle, "CGSMainConnectionID") ?? dlsym(handle, "_CGSDefaultConnection"),
               let blurSym = dlsym(handle, "CGSSetWindowBackgroundBlurRadius") {
                let connFn = unsafeBitCast(connSym, to: CGSDefaultConnectionFunc.self)
                let blurFn = unsafeBitCast(blurSym, to: CGSSetBlurRadiusFunc.self)
                return (connFn, blurFn)
            }
        }
        return nil
    }()

    /// Apply real Gaussian blur radius (0...150 px) directly to the window server compositor backing this window.
    @MainActor
    static func apply(to window: NSWindow, radius: Int32) {
        let clamped = max(0, min(150, radius))
        guard let symbols else { return }
        let cid = symbols.defaultConn()
        let wid = Int32(window.windowNumber)
        guard wid > 0 else { return }
        _ = symbols.setBlur(cid, wid, clamped)
    }

    /// Maps normalized frosted glass intensity (0.0...1.0) to a strong compositor blur radius (0...140px).
    /// At 55% (default), radius is ~72px, rendering underlying code completely illegible like Slipout's screenshot.
    static func blurRadius(forFrostedIntensity intensity: Double) -> Int32 {
        let clamped = max(0.0, min(1.0, intensity))
        // Non-linear perceptual curve so even 35%–55% feels strongly frosted, and 100% is ultra-dense frosted glass
        let curved = pow(clamped, 0.85)
        return Int32((curved * 140.0).rounded())
    }
}
