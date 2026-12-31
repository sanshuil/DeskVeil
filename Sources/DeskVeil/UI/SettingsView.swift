import AppKit
import DeskVeilCore
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Navigation State

@MainActor
private final class MainSettingsNavigationState: ObservableObject {
    enum Section: String, CaseIterable, Identifiable {
        case console = "锁屏控制台"
        case appearance = "锁屏外观"
        case aiTools = "AI 编程工具"
        case password = "密码管理"
        case guide = "使用说明"
        case general = "通用设置"

        var id: String { rawValue }

        var icon: String {
            switch self {
            case .console: return "square.grid.2x2"
            case .appearance: return "photo.on.rectangle.angled"
            case .aiTools: return "waveform.path.ecg"
            case .password: return "key"
            case .guide: return "questionmark.circle"
            case .general: return "gearshape"
            }
        }

        var subtitle: String {
            switch self {
            case .console:
                return "离开时锁定操作，让工作照常运行，还可调节透明度随时查看进度。"
            case .appearance:
                return "选择锁屏外观与桌面透明度，从全屏护隐私到透明看进度自由切换。"
            case .aiTools:
                return "自动追踪本机会话并在锁屏显示进度；增强上报与批量分发均为可选。"
            case .password:
                return "管理独立解锁密码、Touch ID、全局快捷键与底层键鼠拦截权限。"
            case .guide:
                return "快速了解栖幕 DeskVeil 的锁屏模式、隐私保护与 AI 实时进度接入。"
            case .general:
                return "配置开机自启与本地离线状态接收服务。"
            }
        }

        static let primarySections: [Section] = [.console, .appearance, .aiTools, .password]
        static let secondarySections: [Section] = [.guide, .general]
    }

    @Published var selected: Section = .console
    @Published var connectedToolCount: Int = 0
}

// MARK: - Async Magpie CLI Helper (off MainActor)

private enum MagpieCLIHelper {
    static let defaultAgents = "agy,antigravity,claude,codex,copilot,cursor,dsh,opencode"

    static func binaryPath() -> String? {
        let candidates = [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/magpie").path,
            "/usr/local/bin/magpie",
            "/opt/homebrew/bin/magpie"
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func resolveMCPBinaryPath() -> String {
        AIToolIntegrator.resolveMCPBinaryPath()
    }

    static func addCommand(mcpBinaryPath: String) -> String {
        "magpie library mcp add deskveil \(mcpBinaryPath) serve agents=\(defaultAgents) --local && magpie library sync"
    }

    /// Reads the agent list a user has configured for deskveil. Never invent one: the app used to
    /// overwrite a hand-picked list with a hard-coded default on every "update".
    static func configuredAgents() -> [String] {
        let res = run(["library", "mcp", "show", "deskveil"])
        guard res.status == 0,
              let data = res.output.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let agents = object["agents"] as? [String] else {
            return []
        }
        return agents
    }

    /// Replaces only the executable path of an existing definition, keeping the user's choice of
    /// agents and every other setting intact. `mcp here` is magpie's own command for this.
    static func updateCommandOnly(mcpBinaryPath: String) -> (status: Int32, output: String) {
        let res = run(["library", "mcp", "here", "deskveil", mcpBinaryPath, "serve"])
        if res.status == 0 {
            _ = run(["library", "sync"])
        }
        return res
    }

    static func run(_ arguments: [String]) -> (status: Int32, output: String) {
        guard let magpiePath = binaryPath() else {
            return (-1, "未检测到 magpie CLI")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: magpiePath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
            process.waitUntilExit()
            let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return (process.terminationStatus, output)
        } catch {
            return (-1, error.localizedDescription)
        }
    }

    static func isConnected() -> Bool {
        let res = run(["library", "mcp", "show", "deskveil"])
        return res.status == 0 && !res.output.isEmpty
    }
}

// MARK: - Root macOS Sidebar Settings Window

struct SettingsView: View {
    @ObservedObject var appState: AppState
    @StateObject private var nav = MainSettingsNavigationState()

    var body: some View {
        HStack(spacing: 0) {
            sidebar
                .frame(width: 210)

            Divider()

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 860, idealWidth: 960, minHeight: 590, idealHeight: 650)
        .ignoresSafeArea(.all, edges: .top)
        .task {
            await refreshConnectedSummary()
        }
    }

    // MARK: Native macOS Translucent Sidebar

    private var sidebar: some View {
        ZStack {
            VisualEffectBackdrop(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                // Brand block beneath macOS traffic lights
                HStack(spacing: 11) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.accentColor.opacity(0.28),
                                        Color.accentColor.opacity(0.12)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(Color.accentColor.opacity(0.32), lineWidth: 0.75)
                            )
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Color.accentColor)
                    }
                    .frame(width: 36, height: 36)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("栖幕")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text("D e s k V e i l")
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 42)
                .padding(.bottom, 22)

                // Primary navigation items
                VStack(spacing: 3) {
                    ForEach(MainSettingsNavigationState.Section.primarySections) { section in
                        sidebarRow(section)
                    }
                }
                .padding(.horizontal, 10)

                Spacer()

                // Secondary utility items pinned to bottom
                VStack(spacing: 3) {
                    ForEach(MainSettingsNavigationState.Section.secondarySections) { section in
                        sidebarRow(section)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 16)
            }
        }
    }

    private func sidebarRow(_ section: MainSettingsNavigationState.Section) -> some View {
        let isSelected = nav.selected == section
        return Button {
            withAnimation(.easeInOut(duration: 0.14)) {
                nav.selected = section
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: section.icon)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 20, alignment: .center)

                Text(section.rawValue)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)

                Spacer()

                if section == .aiTools {
                    if appState.waitingApprovalCount > 0 {
                        Text("\(appState.waitingApprovalCount)")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.orange, in: Capsule())
                    } else if appState.errorCount > 0 {
                        Text("\(appState.errorCount)")
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.red, in: Capsule())
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7.5)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .background(
                isSelected ? Color.accentColor.opacity(0.15) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .stroke(isSelected ? Color.accentColor.opacity(0.22) : Color.clear, lineWidth: 0.5)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: Detail Pane

    private var detailPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            detailHeader
                .padding(.horizontal, 28)
                .padding(.top, 30)
                .padding(.bottom, 18)

            Group {
                switch nav.selected {
                case .console:
                    LockConsolePage(
                        appState: appState,
                        connectedToolCount: nav.connectedToolCount,
                        onOpenAITools: { nav.selected = .aiTools },
                        onOpenAppearance: { nav.selected = .appearance }
                    )
                case .appearance:
                    LockAppearancePage(
                        appState: appState,
                        onOpenAITools: { nav.selected = .aiTools }
                    )
                case .aiTools:
                    AIIntegrationsPage(
                        appState: appState,
                        onConnectedCountChanged: { count in
                            nav.connectedToolCount = count
                        }
                    )
                case .password:
                    PasswordSecurityPage(appState: appState)
                case .guide:
                    UsageGuidePage(appState: appState)
                case .general:
                    GeneralSettingsPage(appState: appState)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var detailHeader: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Text(nav.selected.rawValue)
                    .font(.system(size: 24, weight: .bold))
                    .foregroundStyle(.primary)
                Text(nav.selected.subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 12)

            // Live lock state capsule
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isLocked ? Color.accentColor : Color.green)
                    .frame(width: 7, height: 7)
                Text(appState.isLocked ? "桌面已锁定" : "桌面已解锁")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(appState.isLocked ? Color.accentColor : Color.green)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 5.5)
            .background(
                (appState.isLocked ? Color.accentColor : Color.green).opacity(0.11),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .stroke((appState.isLocked ? Color.accentColor : Color.green).opacity(0.24), lineWidth: 0.75)
            )
        }
    }

    private func refreshConnectedSummary() async {
        let mcpPath = MagpieCLIHelper.resolveMCPBinaryPath()
        let count = await Task.detached(priority: .utility) {
            let integrator = AIToolIntegrator(mcpBinaryPath: mcpPath)
            let directConnected = integrator.scanAll().filter(\.isConnected).count
            let magpieConnected = MagpieCLIHelper.isConnected() ? 1 : 0
            return max(directConnected, magpieConnected)
        }.value
        nav.connectedToolCount = count
    }
}

// MARK: - Shared Native macOS Surface Helpers

private struct MacCard<Content: View>: View {
    var padding: CGFloat = 14
    var cornerRadius: CGFloat = 12
    @ViewBuilder let content: () -> Content

    var body: some View {
        content()
            .padding(padding)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(Color.primary.opacity(0.09), lineWidth: 0.75)
            )
    }
}

private struct BadgeInfo {
    let title: String
    let color: Color
}

/// One tool's tracking switch, extracted to keep the page body type-checkable.
private struct ToolTrackingCard: View {
    let item: AIToolIntegrationStatus
    let tracking: Bool
    let badge: BadgeInfo
    let hint: String
    let onToggle: @MainActor @Sendable (Bool) -> Void

    var body: some View {
        MacCard(padding: 12, cornerRadius: 11) {
            HStack(spacing: 10) {
                MacIconBadge(
                    symbol: item.tool.symbolName,
                    tint: tracking ? .accentColor : .secondary,
                    size: 30
                )
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(item.tool.displayName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tracking ? .primary : .secondary)
                        Text(badge.title)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(badge.color.opacity(0.14), in: Capsule())
                            .foregroundStyle(badge.color)
                    }
                    Text(hint)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
                Toggle("", isOn: Binding(get: { tracking }, set: { onToggle($0) }))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
        }
        .opacity(tracking ? 1 : 0.6)
    }
}

private struct MacIconBadge: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 32

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(tint.opacity(0.20), lineWidth: 0.5)
                )
            Image(systemName: symbol)
                .font(.system(size: size * 0.44, weight: .semibold))
                .foregroundStyle(tint)
        }
        .frame(width: size, height: size)
    }
}

/// Lightweight checkerboard pattern for transparent wallpaper preview thumbnails.
private struct CheckerboardPattern: View {
    var squareSize: CGFloat = 8

    var body: some View {
        Canvas { context, size in
            let cols = Int(ceil(size.width / squareSize))
            let rows = Int(ceil(size.height / squareSize))
            for r in 0..<rows {
                for c in 0..<cols {
                    let isLight = (r + c).isMultiple(of: 2)
                    let rect = CGRect(
                        x: CGFloat(c) * squareSize,
                        y: CGFloat(r) * squareSize,
                        width: squareSize,
                        height: squareSize
                    )
                    context.fill(
                        Path(rect),
                        with: .color(isLight ? Color.white.opacity(0.18) : Color.black.opacity(0.28))
                    )
                }
            }
        }
    }
}

// MARK: - Live Lock Screen Preview Banner (shared by Console & Appearance pages)

private struct LockPreviewBanner: View {
    @ObservedObject var appState: AppState
    var height: CGFloat = 186
    var showCarouselControls: Bool = true
    var showExpandButton: Bool = true

    private var previewThemes: [LockTheme] {
        LockTheme.allCases
    }

    private var sampleTasks: [AITaskItem] {
        if !appState.tasks.isEmpty {
            return appState.tasks
        }
        let now = Date()
        return [
            AITaskItem(
                id: "preview-1",
                tool: .claudeCode,
                title: "重构锁屏毛玻璃卡片",
                detail: "等待审批 · Bash",
                state: .waitingApproval,
                updatedAt: now
            ),
            AITaskItem(
                id: "preview-2",
                tool: .codex,
                title: "优化暗色模式文字对比度",
                detail: "已完成",
                state: .completed,
                updatedAt: now.addingTimeInterval(-40)
            )
        ]
    }

    var body: some View {
        let theme = appState.settings.selectedTheme
        let intensity = appState.settings.intensity(for: theme)

        ZStack {
            // Simulated desktop wallpaper behind translucent themes
            simulatedDesktopBackdrop

            // Active lock theme overlay
            LockBackdropView(
                theme: theme,
                intensity: intensity,
                customWallpaperPath: appState.settings.customWallpaperPath,
                isPreviewCanvas: true
            )
            .blur(radius: theme == .frostedGlass ? CGFloat(intensity * 18.0) : 0)

            // Subtle simulated frosted bloom for frostedGlass inside preview canvas
            if theme == .frostedGlass {
                Color.white.opacity(0.04 + intensity * 0.08)
            }

            // Center preview content — mirrors LockOverlayView:
            // minimalLockMode hides the clock & status pill, while still showing AI progress if enabled.
            if appState.settings.minimalLockMode {
                if appState.settings.showAIProgress {
                    previewAICard
                } else {
                    Text("简洁锁屏模式 · 仅右下角显示解锁栏")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.78))
                }
            } else {
                VStack(spacing: 8) {
                    Text("09:41")
                        .font(.system(size: appState.settings.showAIProgress ? 28 : 38, weight: .thin, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.94))
                        .shadow(color: .black.opacity(0.30), radius: 6, y: 2)
                    if appState.settings.showAIProgress {
                        previewAICard
                    } else {
                        Text("已隐藏 AI 进度面板")
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.75))
                    }
                }
            }

            // Top-left carousel indicator pill (click dots to cycle themes)
            if showCarouselControls {
                VStack {
                    HStack {
                        HStack(spacing: 5) {
                            ForEach(previewThemes) { item in
                                let active = (item == theme)
                                Capsule()
                                    .fill(active ? Color.white : Color.white.opacity(0.45))
                                    .frame(width: active ? 16 : 5, height: 5)
                                    .contentShape(Rectangle().inset(by: -4))
                                    .onTapGesture {
                                        withAnimation(.easeInOut(duration: 0.18)) {
                                            appState.settings.selectedTheme = item
                                        }
                                    }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.46), in: Capsule())
                        .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.5))

                        Spacer()

                        if showExpandButton {
                            Button {
                                appState.lock()
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .frame(width: 28, height: 28)
                                    .background(Color.black.opacity(0.46), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(Color.white.opacity(0.16), lineWidth: 0.5)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help("立即全屏测试锁屏效果")
                        }
                    }
                    .padding(14)
                    Spacer()
                }
            }

            // Bottom-right unlock pill preview
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    HStack(spacing: 6) {
                        Text(appState.hasPassword ? "解锁密码" : "回车解锁")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.78))
                        Spacer(minLength: 20)
                        if appState.settings.enableTouchID && appState.authManager.canUseBiometrics {
                            Image(systemName: "touchid")
                                .font(.system(size: 11))
                                .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.46))
                        }
                    }
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .frame(width: 118)
                    .background(Color.black.opacity(0.56), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.white.opacity(0.20), lineWidth: 0.5)
                    )
                    .padding(14)
                }
            }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(Color.primary.opacity(0.14), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
        .environment(\.colorScheme, .dark)
    }

    private var simulatedDesktopBackdrop: some View {
        ZStack {
            // Vivid macOS Sonoma/Sequoia-inspired abstract mesh gradient so frosted & transparent states read clearly
            LinearGradient(
                colors: [
                    Color(red: 0.34, green: 0.62, blue: 0.96),
                    Color(red: 0.86, green: 0.44, blue: 0.60),
                    Color(red: 0.96, green: 0.76, blue: 0.42)
                ],
                startPoint: .bottomLeading,
                endPoint: .topTrailing
            )
            RadialGradient(
                colors: [Color(red: 0.98, green: 0.52, blue: 0.36).opacity(0.78), .clear],
                center: .init(x: 0.22, y: 0.30),
                startRadius: 10,
                endRadius: 210
            )
            RadialGradient(
                colors: [Color(red: 0.38, green: 0.76, blue: 0.98).opacity(0.65), .clear],
                center: .init(x: 0.78, y: 0.75),
                startRadius: 10,
                endRadius: 200
            )
            // Simulated subtle IDE code hints visible when transparent
            if appState.settings.selectedTheme == .pureTransparent {
                VStack(alignment: .leading, spacing: 5) {
                    Text("func applyLiveSettingsIfNeeded() {")
                    Text("    overlayController?.updateBackdropBlur()")
                    Text("    wakeController.acquire(.displayAwake)")
                    Text("}")
                }
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.55))
                .padding(10)
                .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 8))
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                .padding(16)
            }
        }
        .drawingGroup()
    }

    @ViewBuilder
    private var previewAICard: some View {
        if appState.settings.hideTaskTitles {
            let waiting = sampleTasks.filter { $0.state == .waitingApproval }.count
            let working = sampleTasks.filter { $0.state == .working }.count
            let errors = sampleTasks.filter { $0.state == .error }.count
            let completed = sampleTasks.filter { $0.state == .completed }.count
            HStack(spacing: 12) {
                if waiting > 0 {
                    HStack(spacing: 5) {
                        Circle().fill(.orange).frame(width: 6, height: 6)
                        Text("\(waiting) 项等待审批")
                            .foregroundStyle(Color(red: 0.98, green: 0.74, blue: 0.34))
                    }
                }
                if working > 0 {
                    HStack(spacing: 5) {
                        Circle().fill(Color(red: 0.45, green: 0.68, blue: 1.0)).frame(width: 6, height: 6)
                        Text("\(working) 项执行中")
                            .foregroundStyle(.white.opacity(0.92))
                    }
                }
                if errors > 0 {
                    HStack(spacing: 5) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 9))
                            .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
                        Text("\(errors) 项异常")
                            .foregroundStyle(Color(red: 1.0, green: 0.56, blue: 0.56))
                    }
                }
                if completed > 0 {
                    HStack(spacing: 5) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.green)
                        Text("\(completed) 项已完成")
                            .foregroundStyle(.white.opacity(0.86))
                    }
                }
            }
            .font(.system(size: 11.5, weight: .medium))
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.76), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.6))
        } else {
            let visible = Array(sampleTasks.prefix(2))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(visible.enumerated()), id: \.element.id) { idx, item in
                    if idx > 0 {
                        Rectangle()
                            .fill(.white.opacity(0.10))
                            .frame(height: 0.5)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Image(systemName: item.tool.symbolName)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(item.tool == .claudeCode ? Color.orange : Color(red: 0.54, green: 0.74, blue: 1.0))
                            Text(item.tool.displayName)
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.72))
                            Spacer()
                        }
                        HStack(spacing: 10) {
                            Text(item.title)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.white.opacity(0.95))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            previewPill(for: item)
                        }
                    }
                }
            }
            .padding(.horizontal, 15)
            .padding(.vertical, 12)
            .frame(width: 286)
            .background(Color(red: 0.10, green: 0.10, blue: 0.13).opacity(0.78), in: RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .stroke(.white.opacity(0.18), lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
        }
    }

    private func previewPill(for item: AITaskItem) -> some View {
        let isWaiting = item.state == .waitingApproval
        let isDone = item.state == .completed
        return HStack(spacing: 4) {
            if isDone {
                Image(systemName: "checkmark")
                    .font(.system(size: 8.5, weight: .bold))
            } else {
                Circle()
                    .fill(isWaiting ? Color.orange : Color.accentColor)
                    .frame(width: 5, height: 5)
            }
            Text(item.detail)
                .font(.system(size: 9.5, weight: .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isWaiting ? Color(red: 0.99, green: 0.76, blue: 0.36) : (isDone ? Color(red: 0.42, green: 0.88, blue: 0.58) : .white))
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            (isWaiting ? Color.orange : (isDone ? Color.green : Color.accentColor)).opacity(0.20),
            in: Capsule()
        )
        .overlay(
            Capsule().stroke(
                (isWaiting ? Color.orange : (isDone ? Color.green : Color.accentColor)).opacity(0.38),
                lineWidth: 0.5
            )
        )
    }
}

// MARK: - 1. 锁屏控制台 (Lock Console)

private struct LockConsolePage: View {
    @ObservedObject var appState: AppState
    let connectedToolCount: Int
    let onOpenAITools: () -> Void
    let onOpenAppearance: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                LockPreviewBanner(
                    appState: appState,
                    height: 190,
                    showCarouselControls: true,
                    showExpandButton: true
                )

                // Prominent macOS primary Lock CTA with native keycaps
                Button {
                    appState.lock()
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 14, weight: .semibold))
                        Text("立即锁屏")
                            .font(.system(size: 14.5, weight: .semibold))
                        Spacer()
                        HotkeyCapGroup(
                            keyCode: appState.settings.hotkeyKeyCode,
                            modifiers: appState.settings.hotkeyModifiers,
                            foreground: .white.opacity(0.95),
                            background: Color.white.opacity(0.18),
                            border: Color.white.opacity(0.32)
                        )
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12.5)
                    .background(
                        LinearGradient(
                            colors: [Color.accentColor, Color.accentColor.opacity(0.86)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(Color.white.opacity(0.20), lineWidth: 0.5)
                    )
                    .shadow(color: Color.accentColor.opacity(0.24), radius: 8, y: 3)
                }
                .buttonStyle(.plain)

                // Section header
                HStack {
                    Text("锁定选项")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Button {
                        onOpenAppearance()
                    } label: {
                        HStack(spacing: 3) {
                            Text("当前外观：\(appState.settings.selectedTheme.displayName)")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.top, 2)

                // Two-column quick option cards
                HStack(spacing: 12) {
                    MacCard(padding: 14) {
                        HStack(spacing: 12) {
                            MacIconBadge(symbol: "macwindow", tint: .accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("简洁锁屏")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("界面简洁，仅右下角显示密码框")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            Toggle("", isOn: $appState.settings.minimalLockMode)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }

                    MacCard(padding: 14) {
                        HStack(spacing: 12) {
                            MacIconBadge(symbol: "waveform.path.ecg", tint: .mint)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("AI 实时进度")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Button(action: onOpenAITools) {
                                    Text(
                                        connectedToolCount > 0
                                            ? "已接入 \(connectedToolCount) 款工具 · 点击管理"
                                            : "自动监听本地会话 · 点击管理"
                                    )
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                }
                                .buttonStyle(.plain)
                            }
                            Spacer(minLength: 6)
                            Toggle("", isOn: $appState.settings.showAIProgress)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }
                    }
                }

                // Keep Awake compound card (matches macOS grouped nested layout)
                MacCard(padding: 14) {
                    VStack(spacing: 12) {
                        HStack(spacing: 12) {
                            MacIconBadge(symbol: "sun.max", tint: .orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("保持唤醒")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("锁定期间防止休眠，解锁后自动恢复")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: $appState.settings.keepSystemAwake)
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                        }

                        HStack(spacing: 10) {
                            // Sub-card 1: Keep background running
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("保持后台运行")
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Spacer()
                                    HStack(spacing: 4) {
                                        Image(systemName: appState.settings.keepSystemAwake ? "checkmark.circle.fill" : "minus.circle")
                                            .font(.system(size: 10.5))
                                        Text(appState.settings.keepSystemAwake ? "随唤醒生效" : "未开启")
                                            .font(.system(size: 10.5, weight: .medium))
                                    }
                                    .foregroundStyle(appState.settings.keepSystemAwake ? Color.green : Color.secondary)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(
                                        (appState.settings.keepSystemAwake ? Color.green : Color.secondary).opacity(0.12),
                                        in: Capsule()
                                    )
                                }
                                Text("阻止系统休眠，后台任务与 AI 代理不断档")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
                            )

                            // Sub-card 2: Keep display on
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Text("保持屏幕常亮")
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Spacer()
                                    Toggle("", isOn: $appState.settings.keepDisplayOn)
                                        .labelsHidden()
                                        .toggleStyle(.switch)
                                        .controlSize(.small)
                                        .disabled(!appState.settings.keepSystemAwake)
                                }
                                Text("阻止屏幕熄灭，避免触发系统锁屏")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(11)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(Color.primary.opacity(0.07), lineWidth: 0.5)
                            )
                            .opacity(appState.settings.keepSystemAwake ? 1.0 : 0.55)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }
}

// MARK: - 2. 锁屏外观 (Lock Appearance)

private struct LockAppearancePage: View {
    @ObservedObject var appState: AppState
    let onOpenAITools: () -> Void

    private var selectedTheme: LockTheme {
        appState.settings.selectedTheme
    }

    private var intensityBinding: Binding<Double> {
        Binding(
            get: { appState.settings.intensity(for: selectedTheme) },
            set: { appState.settings.setIntensity($0, for: selectedTheme) }
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                LockPreviewBanner(
                    appState: appState,
                    height: 152,
                    showCarouselControls: false,
                    showExpandButton: true
                )

                // Wallpaper Gallery Row
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("壁纸")
                            .font(.system(size: 13.5, weight: .semibold))
                        Spacer()
                        if selectedTheme == .customWallpaper {
                            Button("更换自定义图片…") {
                                chooseWallpaper()
                            }
                            .controlSize(.small)
                        }
                    }

                    LazyVGrid(
                        columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 6),
                        spacing: 10
                    ) {
                        ForEach(LockTheme.allCases) { theme in
                            wallpaperCard(theme)
                        }
                    }
                }

                // Intensity Slider Bar
                MacCard(padding: 14) {
                    HStack(spacing: 14) {
                        Text(selectedTheme.intensityLabel)
                            .font(.system(size: 13, weight: .semibold))
                            .frame(minWidth: 64, alignment: .leading)

                        Slider(value: intensityBinding, in: 0.05...1.0)
                            .tint(Color.accentColor)

                        Text("\(Int((appState.settings.intensity(for: selectedTheme) * 100).rounded()))%")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 42, alignment: .trailing)
                    }
                }

                // Lock Content Universal Options
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Text("锁屏内容")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("所有壁纸通用")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }

                    MacCard(padding: 0) {
                        VStack(spacing: 0) {
                            appearanceOptionRow(
                                icon: "macwindow",
                                tint: .accentColor,
                                title: "简洁锁屏",
                                subtitle: "界面简洁，仅右下角显示密码框",
                                isOn: $appState.settings.minimalLockMode
                            )

                            Divider().padding(.leading, 56)

                            appearanceOptionRow(
                                icon: "waveform.path.ecg",
                                tint: .mint,
                                title: "AI 实时进度",
                                subtitle: "在锁屏画面实时展示 AI 编程进度与等待审批提醒。",
                                isOn: $appState.settings.showAIProgress,
                                trailingActionTitle: "管理工具",
                                trailingAction: onOpenAITools
                            )

                            Divider().padding(.leading, 56)

                            appearanceOptionRow(
                                icon: "eye.slash",
                                tint: .indigo,
                                title: "隐藏任务标题（隐私模式）",
                                subtitle: "锁屏时仅显示简洁状态胶囊，不展示具体任务标题。",
                                isOn: $appState.settings.hideTaskTitles
                            )
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }

    private func wallpaperCard(_ theme: LockTheme) -> some View {
        let isSelected = (selectedTheme == theme)
        let pct = Int((appState.settings.intensity(for: theme) * 100).rounded())

        return Button {
            withAnimation(.easeInOut(duration: 0.16)) {
                appState.settings.selectedTheme = theme
            }
            if theme == .customWallpaper && appState.settings.customWallpaperPath == nil {
                chooseWallpaper()
            }
        } label: {
            VStack(spacing: 0) {
                ZStack(alignment: .topTrailing) {
                    thumbnailGraphic(theme)
                        .frame(height: 62)
                        .clipped()

                    if theme == .frostedGlass || theme == .pureTransparent {
                        Text("\(pct)%")
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.55), in: Capsule())
                            .padding(5)
                    }
                }

                HStack(spacing: 4) {
                    Text(theme.displayName)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6.5)
                .background(Color(nsColor: .controlBackgroundColor))
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        isSelected ? Color.accentColor : Color.primary.opacity(0.11),
                        lineWidth: isSelected ? 2 : 0.75
                    )
            )
            .shadow(color: isSelected ? Color.accentColor.opacity(0.18) : .clear, radius: 6, y: 2)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func thumbnailGraphic(_ theme: LockTheme) -> some View {
        switch theme {
        case .midnightRidge:
            LinearGradient(
                colors: [
                    Color(red: 0.03, green: 0.06, blue: 0.14),
                    Color(red: 0.12, green: 0.25, blue: 0.52),
                    Color(red: 0.03, green: 0.05, blue: 0.11)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .amberTwilight:
            LinearGradient(
                colors: [
                    Color(red: 0.11, green: 0.05, blue: 0.05),
                    Color(red: 0.42, green: 0.20, blue: 0.09),
                    Color(red: 0.10, green: 0.04, blue: 0.04)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .celadonRipple:
            LinearGradient(
                colors: [
                    Color(red: 0.03, green: 0.11, blue: 0.12),
                    Color(red: 0.12, green: 0.42, blue: 0.39),
                    Color(red: 0.03, green: 0.09, blue: 0.10)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .frostedGlass:
            LinearGradient(
                colors: [
                    Color(red: 0.96, green: 0.62, blue: 0.44),
                    Color(red: 0.84, green: 0.48, blue: 0.72),
                    Color(red: 0.44, green: 0.68, blue: 0.96)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        case .pureTransparent:
            CheckerboardPattern(squareSize: 7)
                .background(Color(red: 0.12, green: 0.13, blue: 0.16))
        case .customWallpaper:
            if let path = appState.settings.customWallpaperPath,
               let image = WallpaperImageCache.shared.thumbnail(atPath: path, maxPixelSize: 320) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                ZStack {
                    Color.primary.opacity(0.06)
                    Image(systemName: "photo.badge.plus")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func appearanceOptionRow(
        icon: String,
        tint: Color,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>,
        trailingActionTitle: String? = nil,
        trailingAction: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 12) {
            MacIconBadge(symbol: icon, tint: tint)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            if let actionTitle = trailingActionTitle, let action = trailingAction {
                Button(action: action) {
                    HStack(spacing: 3) {
                        Text(actionTitle)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .padding(.trailing, 6)
            }

            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func chooseWallpaper() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            appState.settings.customWallpaperPath = url.path
            appState.settings.selectedTheme = .customWallpaper
        }
    }
}

// MARK: - 3. AI 编程工具 (AI Integrations & Live Queue)

@MainActor
private final class AIIntegrationsLocalState: ObservableObject {
    @Published var statuses: [AIToolIntegrationStatus] = []
    @Published var feedbackMessage: String?
    @Published var isMagpieConnected: Bool = false
    @Published var isBusy: Bool = false
}

private struct AIIntegrationsPage: View {
    @ObservedObject var appState: AppState
    let onConnectedCountChanged: (Int) -> Void

    @StateObject private var local = AIIntegrationsLocalState()

    private var mcpBinaryPath: String {
        MagpieCLIHelper.resolveMCPBinaryPath()
    }

    private var integrator: AIToolIntegrator {
        AIToolIntegrator(mcpBinaryPath: mcpBinaryPath)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Live tracking overview: compact status summary complementing the full queue below.
                MacCard(padding: 15) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(spacing: 8) {
                            MacIconBadge(symbol: "waveform.path.ecg", tint: .green, size: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("正在追踪")
                                    .font(.system(size: 13.5, weight: .semibold))
                                Text("自动扫描本机会话，无需配置即可在锁屏显示")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if appState.tasks.isEmpty {
                                Text("空闲")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("\(appState.tasks.count) 个任务")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.green)
                            }
                        }
                        if appState.tasks.isEmpty {
                            Text("开始使用 Claude Code、Codex、Antigravity、DeepSeek Harness 或 Alma 后，状态会自动出现在下方队列。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 8) {
                                if appState.waitingApprovalCount > 0 {
                                    statusBadge("等待审批 \(appState.waitingApprovalCount)", color: .orange)
                                }
                                if appState.workingCount > 0 {
                                    statusBadge("执行中 \(appState.workingCount)", color: .accentColor)
                                }
                                if appState.errorCount > 0 {
                                    statusBadge("异常 \(appState.errorCount)", color: .red)
                                }
                                if appState.completedCount > 0 {
                                    statusBadge("已完成 \(appState.completedCount)", color: .green)
                                }
                                Spacer()
                                Text("详见下方任务队列")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }

                // Magpie batch distribution — a convenience, not the core capability.
                MacCard(padding: 15) {
                    HStack(spacing: 14) {
                        MacIconBadge(symbol: "sparkles", tint: .accentColor, size: 36)

                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 8) {
                                Text("Magpie 批量分发 MCP")
                                    .font(.system(size: 13.5, weight: .semibold))
                                if local.isMagpieConnected {
                                    Text("已注册")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(.green)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(Color.green.opacity(0.14), in: Capsule())
                                }
                                if local.isBusy {
                                    ProgressView()
                                        .controlSize(.small)
                                }
                            }
                            Text("可选。把 deskveil-mcp 注册到 Magpie Library，由其分发给指定 Agent；更新只改路径，不动你已选的 Agent。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 8) {
                            Button("复制命令") {
                                copyToClipboard(MagpieCLIHelper.addCommand(mcpBinaryPath: mcpBinaryPath))
                                local.feedbackMessage = "已复制 Magpie 注册命令，在终端执行即可"
                            }
                            .controlSize(.small)

                            if local.isMagpieConnected {
                                Button("更新路径") {
                                    runMagpieConnect(enable: true)
                                }
                                .controlSize(.small)
                                .disabled(local.isBusy)

                                Button("移除", role: .destructive) {
                                    runMagpieConnect(enable: false)
                                }
                                .controlSize(.small)
                                .disabled(local.isBusy)
                            } else {
                                Button("注册") {
                                    runMagpieConnect(enable: true)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .disabled(local.isBusy)
                            }
                        }
                    }
                }

                if let msg = local.feedbackMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(msg)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                        Spacer()
                        Button {
                            local.feedbackMessage = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                }

                // Per-tool tracking switches. Each tool gets an on/off that controls whether its
                // tasks reach the lock screen at all.
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("追踪哪些工具")
                            .font(.system(size: 13.5, weight: .semibold))
                        Text("关闭后该工具的任务不再上锁屏，且重启后仍保持关闭。")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("重新扫描") {
                        Task { await refreshScan() }
                    }
                    .controlSize(.small)
                    .disabled(local.isBusy)
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                    ForEach(local.statuses) { item in
                        // Use already-scanned `item.isConnected` for MCP-only tools instead of
                        // synchronously scanning disk on the main thread during SwiftUI render.
                        let tracking = item.tool.supportsPassiveTracking
                            ? appState.settings.isToolEnabled(item.tool)
                            : item.isConnected
                        ToolTrackingCard(
                            item: item,
                            tracking: tracking,
                            badge: trackingBadgeView(item, tracking: tracking),
                            hint: trackingHint(item, tracking: tracking)
                        ) { newValue in
                            appState.setTracking(newValue, for: item.tool)
                            // MCP-only tools change their config; rescan so badge/hint reflect it.
                            if !item.tool.supportsPassiveTracking {
                                Task { await refreshScan() }
                            }
                        }
                    }
                }

                // Generic MCP snippet
                MacCard(padding: 14) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("其他 MCP 工具（Windsurf / Trae / Cline）")
                                .font(.system(size: 13, weight: .semibold))
                            Text("支持任意标准 Stdio MCP 客户端，直接粘贴配置或发给助手。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("复制 MCP JSON") {
                            copyToClipboard(integrator.genericMCPConfigJSON())
                            local.feedbackMessage = "已复制 MCP JSON 配置到剪贴板"
                        }
                        .controlSize(.small)
                        Button("复制一句话提示词") {
                            copyToClipboard(integrator.oneLinePrompt())
                            local.feedbackMessage = "已复制一句话提示词，直接发给 AI 助手即可接入"
                        }
                        .controlSize(.small)
                    }
                }

                // Live task queue
                MacCard(padding: 14) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("锁屏任务队列（\(appState.tasks.count)）")
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Button("注入演示任务") {
                                appState.loadDemoTasks()
                            }
                            .controlSize(.small)
                            Button("清除已完成") {
                                appState.clearCompletedTasks()
                            }
                            .controlSize(.small)
                            .disabled(appState.clearableCompletedCount == 0)
                        }

                        if appState.tasks.isEmpty {
                            Text("暂无实时任务。后台会自动监听 Antigravity / Claude Code / Codex / DeepSeek Harness / Alma 会话，其他工具经 MCP 上报，也可点击「注入演示任务」预览。")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(spacing: 0) {
                                ForEach(Array(appState.tasks.enumerated()), id: \.element.id) { idx, task in
                                    if idx > 0 {
                                        Divider().padding(.vertical, 6)
                                    }
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(trackingDotColor(task.state))
                                            .frame(width: 7, height: 7)
                                        Text(task.tool.displayName)
                                            .font(.system(size: 11.5, weight: .semibold))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 96, alignment: .leading)
                                            .lineLimit(1)
                                        Text(sourceLabel(task.source))
                                            .font(.system(size: 9.5, weight: .medium))
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(Color.primary.opacity(0.06), in: Capsule())
                                            .foregroundStyle(.secondary)
                                        Text(task.title)
                                            .font(.system(size: 12))
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        Text(task.detail.isEmpty ? task.state.displayLabel : task.detail)
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(detailTextColor(task.state))
                                            .lineLimit(1)
                                        Text(AppState.relativeTimeText(from: task.updatedAt))
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(.tertiary)
                                            .monospacedDigit()
                                        Button {
                                            withAnimation(.easeInOut(duration: 0.14)) {
                                                appState.removeTask(id: task.id)
                                            }
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 9.5, weight: .semibold))
                                                .foregroundStyle(.secondary)
                                                .frame(width: 18, height: 18)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .help("从锁屏忽略该任务（该会话有新对话时自动恢复）")
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
        .task {
            await refreshScan()
        }
    }

    private func refreshScan() async {
        local.isBusy = true
        let mcpPath = self.mcpBinaryPath
        let (statuses, magpieConnected) = await Task.detached(priority: .userInitiated) {
            let toolIntegrator = AIToolIntegrator(mcpBinaryPath: mcpPath)
            let scanned = toolIntegrator.scanAll()
            let magpie = MagpieCLIHelper.isConnected()
            return (scanned, magpie)
        }.value

        local.statuses = statuses
        local.isMagpieConnected = magpieConnected
        local.isBusy = false

        let directCount = statuses.filter(\.isConnected).count
        onConnectedCountChanged(max(directCount, magpieConnected ? 1 : 0))
    }

    private func runMagpieConnect(enable: Bool) {
        guard MagpieCLIHelper.binaryPath() != nil else {
            local.feedbackMessage = "未检测到 magpie CLI，请点击「复制命令」手动执行"
            return
        }
        local.isBusy = true
        let mcpPath = self.mcpBinaryPath

        Task {
            let (connected, message) = await Task.detached(priority: .userInitiated) { () -> (Bool, String) in
                if enable {
                    if MagpieCLIHelper.isConnected() {
                        // Already registered: refresh only the executable path. Re-adding here
                        // used to wipe the user's hand-picked agent list.
                        let res = MagpieCLIHelper.updateCommandOnly(mcpBinaryPath: mcpPath)
                        if res.status == 0 {
                            let agents = MagpieCLIHelper.configuredAgents()
                            let scope = agents.isEmpty ? "当前 Agent" : agents.joined(separator: "、")
                            return (true, "已更新 deskveil-mcp 路径，保留原有 Agent 配置（\(scope)）")
                        }
                        return (true, "Magpie 返回错误: \(res.output)")
                    }
                    // First-time setup: register with a sensible default agent list. Users can
                    // change the list later with `magpie library mcp agents deskveil …` and the
                    // app will no longer overwrite it.
                    let res = MagpieCLIHelper.run([
                        "library", "mcp", "add", "deskveil",
                        mcpPath, "serve",
                        "agents=\(MagpieCLIHelper.defaultAgents)",
                        "--local"
                    ])
                    if res.status == 0 {
                        _ = MagpieCLIHelper.run(["library", "sync"])
                        return (true, "已注册 deskveil-mcp，默认分发给 \(MagpieCLIHelper.defaultAgents)。可用 magpie 命令改 Agent 列表。")
                    } else {
                        return (MagpieCLIHelper.isConnected(), "Magpie 返回错误: \(res.output)")
                    }
                } else {
                    let res = MagpieCLIHelper.run(["library", "mcp", "rm", "deskveil"])
                    let stillConnected = MagpieCLIHelper.isConnected()
                    if res.status == 0 || !stillConnected {
                        return (false, "已从 Magpie Library 移除 deskveil MCP")
                    } else {
                        return (stillConnected, "Magpie 返回错误: \(res.output)")
                    }
                }
            }.value

            local.isMagpieConnected = connected
            local.feedbackMessage = message
            local.isBusy = false
            let directCount = local.statuses.filter(\.isConnected).count
            onConnectedCountChanged(max(directCount, connected ? 1 : 0))
        }
    }

    private func copyToClipboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder
    private func statusBadge(_ title: String, color: Color) -> some View {
        Text(title)
            .font(.system(size: 10, weight: .medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func trackingDotColor(_ state: AITaskState) -> Color {
        switch state {
        case .waitingApproval: return .orange
        case .working: return .accentColor
        case .completed: return .green
        case .error: return .red
        case .idle: return .secondary
        }
    }

    private func detailTextColor(_ state: AITaskState) -> Color {
        switch state {
        case .waitingApproval: return .orange
        case .error: return .red
        case .completed: return .green
        default: return .secondary
        }
    }

    private func sourceLabel(_ source: AITaskSource?) -> String {
        switch source {
        case .watch: return "自动监听"
        case .hook: return "Hook"
        case .mcp: return "MCP"
        case nil: return "演示"
        }
    }

    private func trackingBadgeView(_ item: AIToolIntegrationStatus, tracking: Bool) -> BadgeInfo {
        if !tracking {
            return BadgeInfo(title: "已关闭", color: .secondary)
        }
        if !item.isDetected {
            return BadgeInfo(title: "未安装", color: .secondary)
        }
        if item.tool.supportsPassiveTracking {
            return BadgeInfo(title: "自动追踪", color: .green)
        }
        // MCP-only tool with the switch on = injection active.
        return BadgeInfo(title: "上报已开", color: .green)
    }

    /// Plain-language status answering: "is my task on the lock screen, and do I need to act?"
    private func trackingHint(_ item: AIToolIntegrationStatus, tracking: Bool) -> String {
        if !tracking {
            return "已关闭，该工具的任务不会出现在锁屏"
        }
        if !item.isDetected {
            return "未检测到安装；装好后打开开关即可追踪"
        }
        if item.tool.supportsPassiveTracking {
            return "自动读取会话显示任务，无需其他设置"
        }
        // Switch on already performed the injection; nothing else for the user to do.
        return "已注入上报配置，任务会通过 MCP 显示在锁屏"
    }
}

// MARK: - 4. 密码管理 (Password, Touch ID, Hotkey & Accessibility)

@MainActor
private final class SecurityLocalState: ObservableObject {
    @Published var newPassword: String = ""
    @Published var confirmPassword: String = ""
    @Published var passwordStatus: String?
}

private struct PasswordSecurityPage: View {
    @ObservedObject var appState: AppState
    @StateObject private var local = SecurityLocalState()

    var body: some View {
        Form {
            Section("解锁方式") {
                Toggle("启用 Touch ID / 生物识别解锁", isOn: $appState.settings.enableTouchID)

                HStack {
                    Text("独立应用密码状态")
                    Spacer()
                    Text(appState.hasPassword ? "已设置（PBKDF2-HMAC-SHA256）" : "未设置（点击箭头或按回车解锁）")
                        .foregroundStyle(appState.hasPassword ? .green : .secondary)
                }

                SecureField("设置新密码", text: $local.newPassword)
                SecureField("确认新密码", text: $local.confirmPassword)

                HStack(spacing: 10) {
                    Button("保存应用密码") {
                        guard !local.newPassword.isEmpty else {
                            local.passwordStatus = "密码不能为空"
                            return
                        }
                        guard local.newPassword == local.confirmPassword else {
                            local.passwordStatus = "两次输入的密码不一致"
                            return
                        }
                        appState.setPassword(local.newPassword)
                        local.newPassword = ""
                        local.confirmPassword = ""
                        local.passwordStatus = "独立应用密码已保存"
                    }
                    .buttonStyle(.borderedProminent)

                    if appState.hasPassword {
                        Button("清除密码", role: .destructive) {
                            appState.setPassword("")
                            local.passwordStatus = "已清除应用密码"
                        }
                    }

                    if let passwordStatus = local.passwordStatus {
                        Text(passwordStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("全局锁屏快捷键（实时生效）") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("一键锁屏快捷键")
                        Text("在任意应用中按下组合键即可立即锁屏")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    HotkeyRecorderButton(
                        keyCode: appState.settings.hotkeyKeyCode,
                        modifiers: appState.settings.hotkeyModifiers
                    ) { newCode, newMods in
                        appState.settings.hotkeyKeyCode = newCode
                        appState.settings.hotkeyModifiers = newMods
                        appState.registerHotkey()
                    }
                }
            }

            Section("全局键鼠拦截权限（辅助功能）") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(appState.isAccessibilityTrusted ? "已授权辅助功能" : "未授权辅助功能")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(appState.isAccessibilityTrusted ? .green : .orange)
                        Text("授权后可在锁屏时底层拦截 ⌘Tab、⌘Q、功能键、外接键鼠与滚轮误触。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("检查状态") {
                        appState.refreshAccessibilityStatus()
                    }
                    if !appState.isAccessibilityTrusted {
                        Button("前往授权") {
                            InputInterceptor.promptAccessibilityPermission()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding(.horizontal, 12)
    }
}

// MARK: - 5. 使用说明 (Usage Guide)

private struct UsageGuidePage: View {
    @ObservedObject var appState: AppState

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                guideCard(
                    icon: "lock.desktopcomputer",
                    tint: .accentColor,
                    title: "锁屏不中断后台任务",
                    bodyText: "按下 \(GlobalHotkeyManager.describeHotkey(keyCode: appState.settings.hotkeyKeyCode, modifiers: appState.settings.hotkeyModifiers)) 或从菜单栏点击「立即锁屏」，即可全屏覆盖并拦截键鼠误触，同时自动持有系统唤醒锁，让编译、训练与 AI Agent 在离开工位时稳定运行。"
                )

                guideCard(
                    icon: "sparkles.rectangle.stack",
                    tint: .purple,
                    title: "磨砂玻璃与透明模式",
                    bodyText: "在「锁屏外观」中可切换原生磨砂玻璃（实时高斯模糊桌面）或纯透明模式（直接隔屏观察终端输出与日志滚动），每种外观都会独立记住你的强度偏好。"
                )

                guideCard(
                    icon: "waveform.path.ecg",
                    tint: .mint,
                    title: "零配置监听 + MCP 精准状态",
                    bodyText: "栖幕会自动在后台低功耗监听本机 Antigravity、Claude Code、Codex、DeepSeek Harness（DSH）与 Alma 会话；接入 Magpie 或独立 MCP 后，Agent 还能主动推送等待审批提醒与任务标题。"
                )

                guideCard(
                    icon: "eye.slash",
                    tint: .orange,
                    title: "公共场所一键隐私保护",
                    bodyText: "开启「隐藏任务标题（隐私模式）」后，锁屏画面仅展示「X 项等待审批 / 执行中 / 已完成」状态胶囊，不暴露任何项目名与敏感路径，锁屏状态下也可随时在底部切换。"
                )
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
        }
    }

    private func guideCard(icon: String, tint: Color, title: String, bodyText: String) -> some View {
        MacCard(padding: 15) {
            HStack(alignment: .top, spacing: 14) {
                MacIconBadge(symbol: icon, tint: tint, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(bodyText)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
        }
    }
}

// MARK: - 6. 通用设置 (General Settings: Launch at Login & Local Status Server)

@MainActor
private final class GeneralLocalState: ObservableObject {
    @Published var launchAtLogin: Bool = (SMAppService.mainApp.status == .enabled)
    @Published var loginMessage: String?
}

private struct GeneralSettingsPage: View {
    @ObservedObject var appState: AppState
    @StateObject private var local = GeneralLocalState()

    var body: some View {
        Form {
            Section("启动与菜单栏") {
                Toggle("登录 macOS 时自动启动 栖幕 DeskVeil", isOn: Binding(
                    get: { local.launchAtLogin },
                    set: { enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                            local.launchAtLogin = (SMAppService.mainApp.status == .enabled)
                            local.loginMessage = local.launchAtLogin ? "已开启开机自启" : "已关闭开机自启"
                        } catch {
                            local.loginMessage = "注册登录项需要从 .app 启动: \(error.localizedDescription)"
                            local.launchAtLogin = (SMAppService.mainApp.status == .enabled)
                        }
                    }
                ))
                if let msg = local.loginMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("本地状态接收服务（100% 离线 Loopback）") {
                HStack {
                    Text("监听地址")
                    Spacer()
                    Text("127.0.0.1:\(appState.settings.statusServerPort)")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Text("服务状态")
                    Spacer()
                    Label(
                        appState.serverRunning ? "运行中" : "未运行",
                        systemImage: appState.serverRunning ? "checkmark.circle.fill" : "xmark.circle.fill"
                    )
                    .foregroundStyle(appState.serverRunning ? .green : .red)
                }
                if let err = appState.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding(.horizontal, 12)
    }
}
