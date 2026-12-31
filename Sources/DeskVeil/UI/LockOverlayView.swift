import AppKit
import Combine
import DeskVeilCore
import SwiftUI

/// Native AppKit secure text field for the lock overlay:
/// - Guarantees reliable `makeFirstResponder` focus inside a borderless screen-saver NSPanel
/// - Renders a crisp white caret and readable translucent placeholder on dark frosted glass
/// - Handles Return to submit and Escape to clear immediately
private struct LockPasswordField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var onSubmit: () -> Void
    var onEditChange: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSecureTextField {
        let field = NSSecureTextField()
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = .white
        field.usesSingleLineMode = true
        field.lineBreakMode = .byTruncatingHead
        field.placeholderAttributedString = NSAttributedString(
            string: placeholder,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.48),
                .font: NSFont.systemFont(ofSize: 13)
            ]
        )
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ nsView: NSSecureTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text {
            nsView.stringValue = text
        }
        if let editor = nsView.currentEditor() as? NSTextView {
            editor.insertionPointColor = .white
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LockPasswordField

        init(parent: LockPasswordField) {
            self.parent = parent
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            if let field = obj.object as? NSSecureTextField,
               let editor = field.currentEditor() as? NSTextView {
                editor.insertionPointColor = .white
            }
        }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSSecureTextField else { return }
            if parent.text != field.stringValue {
                parent.text = field.stringValue
            }
            parent.onEditChange()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
                parent.text = ""
                if let field = control as? NSSecureTextField {
                    field.stringValue = ""
                }
                return true
            }
            return false
        }
    }
}

@MainActor
private final class LockOverlayLocalState: ObservableObject {
    @Published var passwordInput: String = ""
    @Published var unlockError: Bool = false
    @Published var shakeOffset: CGFloat = 0
    @Published var failedAttempts: Int = 0
    @Published var cooldownRemaining: Int = 0
    var cooldownTask: Task<Void, Never>?

    var isCoolingDown: Bool { cooldownRemaining > 0 }

    func startCooldown(seconds: Int) {
        cooldownTask?.cancel()
        cooldownRemaining = seconds
        cooldownTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.cooldownRemaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { return }
                self.cooldownRemaining = max(0, self.cooldownRemaining - 1)
            }
        }
    }

    deinit {
        cooldownTask?.cancel()
    }
}

struct LockOverlayView: View {
    @ObservedObject var appState: AppState
    let isPrimaryScreen: Bool

    @StateObject private var local = LockOverlayLocalState()

    var body: some View {
        ZStack {
            LockBackdropView(
                theme: appState.settings.selectedTheme,
                intensity: appState.settings.intensity(for: appState.settings.selectedTheme),
                customWallpaperPath: appState.settings.customWallpaperPath,
                isPreviewCanvas: false
            )
            .contentShape(Rectangle())
            .onTapGesture {
                if isPrimaryScreen {
                    appState.overlayController?.focusUnlockField()
                }
            }

            if isPrimaryScreen {
                if appState.settings.minimalLockMode {
                    minimalSlipoutLayout
                } else {
                    standardClockLayout
                }
            } else {
                secondaryScreenBadge
            }
        }
        .onAppear {
            if isPrimaryScreen {
                DispatchQueue.main.async {
                    appState.overlayController?.focusUnlockField()
                }
            }
        }
    }

    // Matches the exact Slipout screenshot layout: centered grouped AI panel + sleek bottom-right unlock pill
    private var minimalSlipoutLayout: some View {
        ZStack {
            if appState.settings.showAIProgress {
                GroupedAIProgressPanel(
                    tasks: appState.tasks,
                    hideTaskTitles: appState.settings.hideTaskTitles,
                    waitingApprovalCount: appState.waitingApprovalCount,
                    workingCount: appState.workingCount,
                    errorCount: appState.errorCount,
                    completedCount: appState.completedCount,
                    onDismiss: { appState.removeTask(id: $0) }
                )
                .frame(maxWidth: 460)
            }

            VStack {
                Spacer()
                HStack(alignment: .bottom) {
                    HStack(spacing: 8) {
                        if appState.settings.showAIProgress {
                            quickPrivacyFooter
                        }
                        if !appState.isInputIntercepting {
                            Label("未拦截快捷键", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(Color.orange)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.ultraThinMaterial, in: Capsule())
                                .background(Color.black.opacity(0.28), in: Capsule())
                                .overlay(Capsule().stroke(Color.orange.opacity(0.35), lineWidth: 0.5))
                        }
                    }
                    .padding(.leading, 28)
                    .padding(.bottom, 28)
                    Spacer()
                    slipoutBottomRightUnlockBar
                        .padding(.trailing, 28)
                        .padding(.bottom, 26)
                }
            }
        }
    }

    // Full mode with clock header + top status pill + centered AI panel + bottom-right unlock pill
    private var standardClockLayout: some View {
        ZStack {
            VStack(spacing: 26) {
                topStatusPill
                    .padding(.top, 28)

                Spacer(minLength: 10)

                clockHeader

                if appState.settings.showAIProgress {
                    GroupedAIProgressPanel(
                        tasks: appState.tasks,
                        hideTaskTitles: appState.settings.hideTaskTitles,
                        waitingApprovalCount: appState.waitingApprovalCount,
                        workingCount: appState.workingCount,
                        errorCount: appState.errorCount,
                        completedCount: appState.completedCount,
                        onDismiss: { appState.removeTask(id: $0) }
                    )
                    .frame(maxWidth: 480)
                }

                Spacer(minLength: 60)
            }
            .padding(.horizontal, 32)

            VStack {
                Spacer()
                HStack {
                    quickPrivacyFooter
                        .padding(.leading, 28)
                        .padding(.bottom, 28)
                    Spacer()
                    slipoutBottomRightUnlockBar
                        .padding(.trailing, 28)
                        .padding(.bottom, 26)
                }
            }
        }
    }

    private var secondaryScreenBadge: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                    Text("栖幕已锁定 ·")
                    LockTimeText()
                }
                .font(.system(size: 13, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.84))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .background(Color.black.opacity(0.28), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
                .padding(24)
            }
        }
    }

    private var topStatusPill: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(appState.isInputIntercepting ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(
                appState.settings.keepSystemAwake
                    ? (appState.settings.keepDisplayOn ? "保后台 · 屏幕常亮" : "保后台 · 允许熄屏")
                    : "已锁定键鼠"
            )
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(0.90))

            if !appState.isInputIntercepting {
                Divider().frame(height: 12).overlay(.white.opacity(0.22))
                Label("未拦截快捷键", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(Color.orange)
            }

            if appState.settings.hideTaskTitles {
                Divider().frame(height: 12).overlay(.white.opacity(0.22))
                Label("隐私保护", systemImage: "eye.slash.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .background(Color.black.opacity(0.26), in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.18), lineWidth: 0.5))
    }

    private var clockHeader: some View {
        LockClockView()
    }

    private var quickPrivacyFooter: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    appState.settings.hideTaskTitles.toggle()
                }
            } label: {
                Label(
                    appState.settings.hideTaskTitles ? "显示任务标题" : "隐藏任务标题",
                    systemImage: appState.settings.hideTaskTitles ? "eye" : "eye.slash"
                )
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.82))
                .padding(.horizontal, 13)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .background(Color.black.opacity(0.26), in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
        }
    }

    // Native macOS frosted bottom-right unlock bar
    private var slipoutBottomRightUnlockBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                if appState.hasPassword {
                    if local.isCoolingDown {
                        Text("错误次数过多，请等待 \(local.cooldownRemaining)s")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Color.orange)
                            .frame(width: 158, height: 18, alignment: .leading)
                    } else {
                        LockPasswordField(
                            text: $local.passwordInput,
                            placeholder: "解锁密码",
                            onSubmit: { attemptPasswordUnlock() },
                            onEditChange: {
                                if local.unlockError {
                                    local.unlockError = false
                                }
                            }
                        )
                        .frame(width: 158, height: 18)
                    }
                } else {
                    Text("按回车或点箭头解锁")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.68))
                        .frame(width: 148, alignment: .leading)
                        .contentShape(Rectangle())
                        .onTapGesture { appState.performUnlock() }
                }

                if appState.settings.enableTouchID && appState.authManager.canUseBiometrics {
                    Button(action: triggerTouchID) {
                        Image(systemName: "touchid")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(Color(red: 1.0, green: 0.45, blue: 0.46))
                    }
                    .buttonStyle(.plain)
                    .help("使用 Touch ID 解锁")
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 10)
            .padding(.vertical, 8)
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onTapGesture {
                if appState.hasPassword {
                    appState.overlayController?.focusUnlockField()
                }
            }
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .background(Color.black.opacity(0.36), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(
                        local.unlockError ? Color.red.opacity(0.85) : Color.white.opacity(0.22),
                        lineWidth: local.unlockError ? 1.2 : 0.6
                    )
            )

            Button {
                if appState.hasPassword {
                    attemptPasswordUnlock()
                } else {
                    appState.performUnlock()
                }
            } label: {
                Image(systemName: "arrow.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .stroke(.white.opacity(0.25), lineWidth: 0.5)
                    )
            }
            .buttonStyle(.plain)
            .help("解锁屏幕")
        }
        .shadow(color: .black.opacity(0.30), radius: 14, y: 6)
        .offset(x: local.shakeOffset)
    }

    private func attemptPasswordUnlock() {
        guard !local.isCoolingDown else { return }
        if appState.unlock(withPassword: local.passwordInput) {
            local.passwordInput = ""
            local.unlockError = false
            local.failedAttempts = 0
        } else {
            local.unlockError = true
            local.passwordInput = ""
            local.failedAttempts += 1
            if local.failedAttempts >= 5 {
                local.failedAttempts = 0
                local.startCooldown(seconds: 5)
            }
            withAnimation(.spring(response: 0.16, dampingFraction: 0.35)) { local.shakeOffset = -10 }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
                withAnimation(.spring(response: 0.16, dampingFraction: 0.35)) { local.shakeOffset = 10 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.65)) { local.shakeOffset = 0 }
                if !local.isCoolingDown {
                    appState.overlayController?.focusUnlockField()
                }
            }
        }
    }

    private func triggerTouchID() {
        Task {
            _ = await appState.unlockWithTouchID()
        }
    }
}

/// Self-contained clock that checks every second but ONLY publishes when the formatted
/// minute/date string actually changes (~1 redraw/min instead of 60 redraws/min).
/// Date formatters are cached statically so they are never recreated.
@MainActor
private final class LockClockModel: ObservableObject {
    @Published private(set) var timeText: String
    @Published private(set) var dateText: String

    private var cancellable: AnyCancellable?

    static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 EEEE"
        return f
    }()

    init() {
        let now = Date()
        self.timeText = Self.timeFormatter.string(from: now)
        self.dateText = Self.dateFormatter.string(from: now)
        self.cancellable = Timer.publish(every: 1, tolerance: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] date in
                guard let self else { return }
                let nextTime = Self.timeFormatter.string(from: date)
                if nextTime != self.timeText {
                    self.timeText = nextTime
                    let nextDate = Self.dateFormatter.string(from: date)
                    if nextDate != self.dateText {
                        self.dateText = nextDate
                    }
                }
            }
    }
}

private struct LockClockView: View {
    @StateObject private var model = LockClockModel()

    var body: some View {
        VStack(spacing: 4) {
            Text(model.timeText)
                .font(.system(size: 72, weight: .thin, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.32), radius: 10, y: 2)
            Text(model.dateText)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.white.opacity(0.80))
        }
    }
}

/// Time-only text (e.g. secondary screen badge) with its own cached formatter.
private struct LockTimeText: View {
    @StateObject private var model = LockClockModel()

    var body: some View {
        Text(model.timeText)
            .monospacedDigit()
    }
}

// MARK: - Grouped AI Progress Panel (Matches Slipout's Unified Dark Glass Card)

struct GroupedAIProgressPanel: View {
    let tasks: [AITaskItem]
    let hideTaskTitles: Bool
    let waitingApprovalCount: Int
    let workingCount: Int
    let errorCount: Int
    let completedCount: Int
    var onDismiss: ((String) -> Void)? = nil

    private var groupedTools: [(tool: AIToolKind, items: [AITaskItem])] {
        var order: [AIToolKind] = []
        var dict: [AIToolKind: [AITaskItem]] = [:]
        for item in tasks {
            if dict[item.tool] == nil {
                order.append(item.tool)
                dict[item.tool] = []
            }
            dict[item.tool]?.append(item)
        }
        return order.map { ($0, dict[$0] ?? []) }
    }

    private var panelBorderColors: [Color] {
        if waitingApprovalCount > 0 {
            return [Color.orange.opacity(0.58), Color.orange.opacity(0.18)]
        }
        if errorCount > 0 {
            return [Color.red.opacity(0.52), Color.red.opacity(0.16)]
        }
        return [.white.opacity(0.24), .white.opacity(0.08)]
    }

    var body: some View {
        if tasks.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .foregroundStyle(Color(red: 0.62, green: 0.74, blue: 0.99))
                Text("暂无活跃 AI 编程任务 · 后台任务安全运行中")
                    .font(.system(size: 13))
                    .foregroundStyle(.white.opacity(0.75))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(.white.opacity(0.18), lineWidth: 0.6)
            )
            .shadow(color: .black.opacity(0.36), radius: 24, y: 10)
        } else if hideTaskTitles {
            // Privacy mode: minimal status pill with zero project/task title exposure
            let hasNamedCount = waitingApprovalCount > 0 || workingCount > 0 || errorCount > 0 || completedCount > 0
            HStack(spacing: 16) {
                if waitingApprovalCount > 0 {
                    HStack(spacing: 6) {
                        Circle().fill(.orange).frame(width: 8, height: 8)
                        Text("\(waitingApprovalCount) 项等待审批")
                            .fontWeight(.semibold)
                            .foregroundStyle(Color(red: 0.98, green: 0.73, blue: 0.30))
                    }
                }
                if workingCount > 0 {
                    HStack(spacing: 6) {
                        Circle().fill(Color(red: 0.45, green: 0.68, blue: 1.0)).frame(width: 8, height: 8)
                        Text("\(workingCount) 项执行中")
                            .foregroundStyle(.white.opacity(0.92))
                    }
                }
                if errorCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
                        Text("\(errorCount) 项异常")
                            .fontWeight(.medium)
                            .foregroundStyle(Color(red: 1.0, green: 0.56, blue: 0.56))
                    }
                }
                if completedCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Color(red: 0.35, green: 0.85, blue: 0.56))
                        Text("\(completedCount) 项已完成")
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                if !hasNamedCount {
                    Text("\(tasks.count) 项后台任务")
                        .foregroundStyle(.white.opacity(0.82))
                }
            }
            .font(.system(size: 13.5))
            .padding(.horizontal, 22)
            .padding(.vertical, 14)
            .background(.ultraThinMaterial, in: Capsule())
            .background(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.65), in: Capsule())
            .overlay(
                Capsule().stroke(
                    waitingApprovalCount > 0
                        ? Color.orange.opacity(0.60)
                        : (errorCount > 0 ? Color.red.opacity(0.55) : Color.white.opacity(0.18)),
                    lineWidth: 0.75
                )
            )
            .shadow(color: .black.opacity(0.38), radius: 20, y: 8)
        } else {
            // Unified native macOS dark glass panel grouped by AI tool
            Group {
                if tasks.count > 5 {
                    ScrollView(.vertical, showsIndicators: false) {
                        groupedTaskListContent
                    }
                    .frame(maxHeight: 340)
                } else {
                    groupedTaskListContent
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .background(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.64), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(
                        LinearGradient(
                            colors: panelBorderColors,
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: (waitingApprovalCount > 0 || errorCount > 0) ? 1.0 : 0.75
                    )
            )
            .shadow(color: .black.opacity(0.42), radius: 26, y: 12)
        }
    }

    private var groupedTaskListContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(groupedTools.enumerated()), id: \.element.tool.id) { groupIdx, group in
                if groupIdx > 0 {
                    Rectangle()
                        .fill(.white.opacity(0.08))
                        .frame(height: 1)
                        .padding(.vertical, 10)
                }

                // Group header: icon + tool name + count
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: group.tool.symbolName)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(toolAccentColor(group.tool))
                        Text(group.tool.displayName)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer()
                    if group.items.count > 1 {
                        Text("\(group.items.count)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.48))
                    }
                }
                .padding(.bottom, 8)

                // Rows in this tool group
                VStack(spacing: 0) {
                    ForEach(Array(group.items.enumerated()), id: \.element.id) { rowIdx, task in
                        if rowIdx > 0 {
                            Rectangle()
                                .fill(.white.opacity(0.06))
                                .frame(height: 1)
                                .padding(.vertical, 9)
                        }
                        LockTaskRow(task: task, pill: taskStatusPill(task), onDismiss: onDismiss)
                    }
                }
            }
        }
    }

    private func toolAccentColor(_ tool: AIToolKind) -> Color {
        switch tool {
        case .claudeCode: return Color(red: 0.90, green: 0.58, blue: 0.42)
        case .codex: return Color(red: 0.56, green: 0.72, blue: 1.0)
        case .antigravity: return Color(red: 0.65, green: 0.60, blue: 1.0)
        case .cursor: return Color(red: 0.45, green: 0.85, blue: 0.95)
        case .geminiCLI: return Color(red: 0.48, green: 0.78, blue: 1.0)
        case .openCode: return Color(red: 0.46, green: 0.88, blue: 0.66)
        case .kimiCode: return Color(red: 0.84, green: 0.68, blue: 1.0)
        case .dsh: return Color(red: 0.38, green: 0.54, blue: 1.0)
        case .alma: return Color(red: 0.98, green: 0.49, blue: 0.62)
        case .mcp: return Color(red: 0.76, green: 0.82, blue: 0.90)
        }
    }

    @ViewBuilder
    private func taskStatusPill(_ task: AITaskItem) -> some View {
        switch task.state {
        case .waitingApproval:
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(red: 0.98, green: 0.72, blue: 0.24))
                    .frame(width: 6, height: 6)
                Text(shortDetail(task, fallback: "等待审批"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color(red: 0.98, green: 0.74, blue: 0.30))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(red: 0.25, green: 0.19, blue: 0.08).opacity(0.95), in: Capsule())
            .overlay(Capsule().stroke(Color(red: 0.65, green: 0.47, blue: 0.16).opacity(0.7), lineWidth: 1))

        case .working:
            HStack(spacing: 5) {
                Circle()
                    .fill(Color(red: 0.42, green: 0.68, blue: 1.0))
                    .frame(width: 6, height: 6)
                Text(shortDetail(task, fallback: "正在执行"))
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.07), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 1))

        case .completed:
            HStack(spacing: 4) {
                Image(systemName: "checkmark")
                    .font(.system(size: 10, weight: .bold))
                Text("已完成")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(Color(red: 0.36, green: 0.86, blue: 0.56))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color(red: 0.09, green: 0.22, blue: 0.15).opacity(0.9), in: Capsule())
            .overlay(Capsule().stroke(Color(red: 0.22, green: 0.54, blue: 0.36).opacity(0.65), lineWidth: 1))

        case .error:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.system(size: 10))
                Text(shortDetail(task, fallback: "执行异常"))
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.48))
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Color.red.opacity(0.16), in: Capsule())
            .overlay(Capsule().stroke(Color.red.opacity(0.45), lineWidth: 1))

        case .idle:
            Text("空闲")
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.55))
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.05), in: Capsule())
        }
    }

    private func shortDetail(_ task: AITaskItem, fallback: String) -> String {
        let trimmed = task.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        if trimmed.count > 22 {
            return String(trimmed.prefix(22)) + "…"
        }
        return trimmed
    }
}

@MainActor
private final class LockTaskRowHoverState: ObservableObject {
    @Published var isHovered: Bool = false
}

private struct LockTaskRow<Pill: View>: View {
    let task: AITaskItem
    let pill: Pill
    let onDismiss: ((String) -> Void)?

    @StateObject private var hover = LockTaskRowHoverState()

    private var canDismiss: Bool {
        onDismiss != nil && (task.state == .completed || task.state == .error || task.state == .idle)
    }

    var body: some View {
        HStack(spacing: 10) {
            Text(task.title)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.95))
                .lineLimit(1)
            Spacer(minLength: 10)
            pill
            if canDismiss && hover.isHovered {
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        onDismiss?(task.id)
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.75))
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .help("从锁屏忽略该任务")
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.12)) {
                hover.isHovered = hovering
            }
        }
    }
}
