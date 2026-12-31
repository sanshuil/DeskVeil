import AppKit
import DeskVeilCore
import ImageIO
import SwiftUI

/// Thread-safe in-memory cache for custom wallpaper images and downsampled thumbnails so
/// SwiftUI body re-evaluations (e.g. 60fps slider drags) never decode images or `stat()`
/// disk repeatedly on the main thread.
final class WallpaperImageCache: @unchecked Sendable {
    static let shared = WallpaperImageCache()

    private let lock = NSLock()
    private var statCache: [String: (checkedAt: CFAbsoluteTime, modTime: Int)] = [:]
    private let statTTL: CFAbsoluteTime = 2.0

    private let fullCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 4
        return c
    }()

    private let thumbnailCache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 8
        return c
    }()

    func image(atPath path: String) -> NSImage? {
        let modTime = cachedModTime(for: path)
        let key = "\(path)#\(modTime)" as NSString
        if let cached = fullCache.object(forKey: key) {
            return cached
        }
        guard let loaded = NSImage(contentsOfFile: path) else {
            return nil
        }
        fullCache.setObject(loaded, forKey: key)
        return loaded
    }

    func thumbnail(atPath path: String, maxPixelSize: Int = 320) -> NSImage? {
        let modTime = cachedModTime(for: path)
        let key = "\(path)#\(modTime)#\(maxPixelSize)" as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }

        let url = URL(fileURLWithPath: path)
        if let source = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                let thumb = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
                thumbnailCache.setObject(thumb, forKey: key)
                return thumb
            }
        }

        return image(atPath: path)
    }

    private func cachedModTime(for path: String) -> Int {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        if let entry = statCache[path], now - entry.checkedAt < statTTL {
            lock.unlock()
            return entry.modTime
        }
        lock.unlock()

        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        let modTime = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)

        lock.lock()
        statCache[path] = (now, modTime)
        lock.unlock()
        return modTime
    }
}

struct VisualEffectBackdrop: NSViewRepresentable {
    var material: NSVisualEffectView.Material
    var blendingMode: NSVisualEffectView.BlendingMode
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != state {
            nsView.state = state
        }
    }
}

struct LockBackdropView: View {
    let theme: LockTheme
    let intensity: Double
    let customWallpaperPath: String?
    /// True when rendered inside the in-app preview canvas (where there is no compositor backdrop behind the window).
    var isPreviewCanvas: Bool = false

    var body: some View {
        ZStack {
            switch theme {
            case .frostedGlass:
                if !isPreviewCanvas {
                    // Combine system behindWindow material + high-radius CGS window blur (applied on LockOverlayWindow)
                    VisualEffectBackdrop(material: .fullScreenUI, blendingMode: .behindWindow)
                        .opacity(min(1.0, 0.35 + intensity * 0.65))
                }
                // Subtle cool slate glass tint so desktop ambiance bleeds through cleanly
                LinearGradient(
                    colors: [
                        Color(red: 0.08, green: 0.10, blue: 0.16).opacity(0.14 + intensity * 0.38),
                        Color(red: 0.06, green: 0.08, blue: 0.13).opacity(0.20 + intensity * 0.42)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

            case .pureTransparent:
                // intensity = transparency (e.g. 95% transparent -> only 5% dark tint so terminal is crystal clear)
                let darkness = max(0.0, 1.0 - intensity)
                Color.black.opacity(darkness * 0.85)

            case .midnightRidge:
                midnightRidgeCanvas
                    .drawingGroup()
                    .opacity(max(0.08, intensity))

            case .amberTwilight:
                amberTwilightCanvas
                    .drawingGroup()
                    .opacity(max(0.08, intensity))

            case .celadonRipple:
                celadonRippleCanvas
                    .drawingGroup()
                    .opacity(max(0.08, intensity))

            case .customWallpaper:
                customWallpaperView
                    .opacity(max(0.08, intensity))
            }
        }
        .ignoresSafeArea()
    }

    private var midnightRidgeCanvas: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.025, green: 0.045, blue: 0.11),
                    Color(red: 0.055, green: 0.11, blue: 0.24),
                    Color(red: 0.02, green: 0.04, blue: 0.09)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [Color(red: 0.22, green: 0.42, blue: 0.82).opacity(0.32), .clear],
                center: .init(x: 0.68, y: 0.26),
                startRadius: 10,
                endRadius: 520
            )
            RadialGradient(
                colors: [Color(red: 0.14, green: 0.28, blue: 0.62).opacity(0.22), .clear],
                center: .init(x: 0.25, y: 0.68),
                startRadius: 20,
                endRadius: 400
            )
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                // Distant ridge
                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.64))
                    path.addCurve(
                        to: CGPoint(x: w * 0.50, y: h * 0.46),
                        control1: CGPoint(x: w * 0.18, y: h * 0.56),
                        control2: CGPoint(x: w * 0.34, y: h * 0.42)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.60),
                        control1: CGPoint(x: w * 0.68, y: h * 0.50),
                        control2: CGPoint(x: w * 0.84, y: h * 0.44)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.14, green: 0.27, blue: 0.54).opacity(0.55), Color(red: 0.03, green: 0.06, blue: 0.14).opacity(0.9)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                // Mid ridge
                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.72))
                    path.addCurve(
                        to: CGPoint(x: w * 0.46, y: h * 0.56),
                        control1: CGPoint(x: w * 0.18, y: h * 0.62),
                        control2: CGPoint(x: w * 0.32, y: h * 0.52)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.67),
                        control1: CGPoint(x: w * 0.66, y: h * 0.61),
                        control2: CGPoint(x: w * 0.82, y: h * 0.53)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.09, green: 0.17, blue: 0.36).opacity(0.74), Color.black.opacity(0.90)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                // Foreground ridge
                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.83))
                    path.addCurve(
                        to: CGPoint(x: w * 0.58, y: h * 0.70),
                        control1: CGPoint(x: w * 0.22, y: h * 0.77),
                        control2: CGPoint(x: w * 0.40, y: h * 0.71)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.79),
                        control1: CGPoint(x: w * 0.78, y: h * 0.69),
                        control2: CGPoint(x: w * 0.88, y: h * 0.77)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(Color(red: 0.025, green: 0.05, blue: 0.11).opacity(0.94))
            }
        }
    }

    private var amberTwilightCanvas: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.09, green: 0.045, blue: 0.055),
                    Color(red: 0.24, green: 0.11, blue: 0.06),
                    Color(red: 0.36, green: 0.17, blue: 0.07),
                    Color(red: 0.07, green: 0.035, blue: 0.04)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color(red: 0.92, green: 0.54, blue: 0.22).opacity(0.34), .clear],
                center: .init(x: 0.70, y: 0.32),
                startRadius: 16,
                endRadius: 500
            )
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.68))
                    path.addCurve(
                        to: CGPoint(x: w * 0.55, y: h * 0.52),
                        control1: CGPoint(x: w * 0.22, y: h * 0.62),
                        control2: CGPoint(x: w * 0.38, y: h * 0.48)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.62),
                        control1: CGPoint(x: w * 0.74, y: h * 0.56),
                        control2: CGPoint(x: w * 0.88, y: h * 0.50)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.48, green: 0.24, blue: 0.10).opacity(0.50), Color(red: 0.08, green: 0.04, blue: 0.03).opacity(0.92)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.82))
                    path.addCurve(
                        to: CGPoint(x: w * 0.64, y: h * 0.70),
                        control1: CGPoint(x: w * 0.26, y: h * 0.78),
                        control2: CGPoint(x: w * 0.44, y: h * 0.70)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.78),
                        control1: CGPoint(x: w * 0.80, y: h * 0.70),
                        control2: CGPoint(x: w * 0.90, y: h * 0.76)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(Color(red: 0.07, green: 0.035, blue: 0.03).opacity(0.90))
            }
        }
    }

    private var celadonRippleCanvas: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.025, green: 0.10, blue: 0.11),
                    Color(red: 0.06, green: 0.21, blue: 0.20),
                    Color(red: 0.025, green: 0.08, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            RadialGradient(
                colors: [Color(red: 0.28, green: 0.76, blue: 0.68).opacity(0.24), .clear],
                center: .init(x: 0.30, y: 0.34),
                startRadius: 24,
                endRadius: 480
            )
            RadialGradient(
                colors: [Color(red: 0.16, green: 0.58, blue: 0.54).opacity(0.26), .clear],
                center: .init(x: 0.76, y: 0.68),
                startRadius: 30,
                endRadius: 440
            )
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height

                Path { path in
                    path.move(to: CGPoint(x: 0, y: h * 0.70))
                    path.addCurve(
                        to: CGPoint(x: w * 0.52, y: h * 0.54),
                        control1: CGPoint(x: w * 0.20, y: h * 0.60),
                        control2: CGPoint(x: w * 0.36, y: h * 0.50)
                    )
                    path.addCurve(
                        to: CGPoint(x: w, y: h * 0.64),
                        control1: CGPoint(x: w * 0.72, y: h * 0.58),
                        control2: CGPoint(x: w * 0.86, y: h * 0.52)
                    )
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.addLine(to: CGPoint(x: 0, y: h))
                    path.closeSubpath()
                }
                .fill(
                    LinearGradient(
                        colors: [Color(red: 0.12, green: 0.36, blue: 0.34).opacity(0.54), Color(red: 0.02, green: 0.08, blue: 0.09).opacity(0.92)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
        }
    }

    @ViewBuilder
    private var customWallpaperView: some View {
        if let path = customWallpaperPath,
           let nsImage = WallpaperImageCache.shared.image(atPath: path) {
            GeometryReader { geo in
                Image(nsImage: nsImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                    .overlay(Color.black.opacity(0.22))
            }
        } else {
            midnightRidgeCanvas
                .drawingGroup()
        }
    }
}
