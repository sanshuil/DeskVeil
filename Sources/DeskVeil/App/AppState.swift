import AppKit
import Combine
import DeskVeilCore
import Foundation

@MainActor
final class AppState: ObservableObject {
    @Published var settings: DeskVeilSettings {
        didSet {
            guard settings != oldValue else { return }
            scheduleSettingsSave()
            applyLiveSettingsIfNeeded(previous: oldValue)
        }
    }
    @Published var isLocked: Bool = false
    @Published var tasks: [AITaskItem] = []
    @Published var hasPassword: Bool = false
    @Published var isAccessibilityTrusted: Bool = InputInterceptor.isAccessibilityTrusted
    @Published var isInputIntercepting: Bool = false
    @Published var serverRunning: Bool = false
    @Published var lastError: String?

    let store = SettingsStore()
    let wakeController = WakeController()
    let inputInterceptor = InputInterceptor()
    let hotkeyManager = GlobalHotkeyManager()
    let authManager = AuthManager()
    var overlayController: LockOverlayController?
    private var statusServer: LocalStatusServer?
    private var sessionWatcher: LocalAISessionWatcher?
    private var pendingSaveTask: Task<Void, Never>?
    private nonisolated(unsafe) var evictionTimer: Timer?

    init() {
        let loaded = store.loadSettings()
        self.settings = loaded
        self.hasPassword = store.hasPassword
        self.dismissedSessions = store.loadDismissedSessions()
        startStatusServer()
        startSessionWatcher()
        registerHotkey()
    }

    func startStatusServer() {
        statusServer?.stop()
        let server = LocalStatusServer(
            port: settings.statusServerPort,
            onUpsert: { [weak self] item in
                Task { @MainActor in
                    self?.upsertTask(item)
                }
            },
            onRemove: { [weak self] sessionId in
                Task { @MainActor in
                    self?.removeTaskFromAgent(id: sessionId)
                }
            },
            onFetchAll: { [weak self] in
                // Snapshot on main actor via semaphore-free fallback: return empty if not needed synchronously,
                // or read cached thread-safe snapshot.
                self?.cachedTasksSnapshot() ?? []
            }
        )
        do {
            try server.start()
            self.statusServer = server
            self.serverRunning = true
        } catch {
            self.serverRunning = false
            self.lastError = "本地状态服务启动失败: \(error.localizedDescription)"
        }
    }

    private let snapshotLock = NSLock()
    private nonisolated(unsafe) var _tasksSnapshot: [AITaskItem] = []

    nonisolated private func cachedTasksSnapshot() -> [AITaskItem] {
        snapshotLock.lock()
        defer { snapshotLock.unlock() }
        return _tasksSnapshot
    }

    private func syncTasksSnapshot() {
        snapshotLock.lock()
        _tasksSnapshot = tasks
        snapshotLock.unlock()
    }

    func startSessionWatcher() {
        sessionWatcher?.stop()
        let watcher = LocalAISessionWatcher { [weak self] watchedItems in
            Task { @MainActor in
                self?.mergeWatchedTasks(watchedItems)
            }
        }
        watcher.updateDisabledTools(settings.disabledTools)
        watcher.start()
        self.sessionWatcher = watcher
        if evictionTimer == nil {
            evictionTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.evictStaleTasks() }
            }
        }
    }

    /// Active reports (hook / MCP) win over passive inference for this long after their last
    /// update; after that the watcher's reading replaces them (the reporter may have exited).
    private static let activeReportWindow: TimeInterval = 120
    /// Items that finished (completed / error / idle) are dropped after this long; items still
    /// marked working/waiting without any update are treated as finished at that point.
    private static let finishedItemTTL: TimeInterval = 30 * 60
    static let defaultTaskTitle = "AI 编程任务"

    /// Sessions the user explicitly cleared, keyed by task id and storing the session's
    /// `updatedAt` at the moment it was dismissed. The watcher re-derives every session from
    /// disk on each scan, so a plain `tasks.removeAll` would resurrect the card three seconds
    /// later. A dismissal therefore sticks until that same session produces newer activity —
    /// at which point the user does want to see it again.
    private var dismissedSessions: [String: Date] = [:]

    /// Persists the dismissal table. Called only where it actually changes, so the 3-second
    /// watcher tick never writes to UserDefaults.
    private func persistDismissals() {
        store.saveDismissedSessions(dismissedSessions)
    }

    /// How long a dismissal is remembered. Long enough to cover a whole work session; the entry
    /// is also dropped as soon as the session shows newer activity.
    private static let dismissedRetention: TimeInterval = 7 * 24 * 60 * 60

    private func mergeWatchedTasks(_ watched: [AITaskItem]) {
        let now = Date()
        var dismissalsChanged = false
        var byID: [String: AITaskItem] = [:]
        // Keep active items (hook / MCP / manual); watcher-owned ones are rebuilt from the scan.
        for item in tasks where item.source != .watch {
            byID[item.id] = item
        }
        for item in watched {
            // Skip sessions the user cleared, unless the session has moved on since then.
            if let dismissedAt = dismissedSessions[item.dismissalHandle] {
                // Only a genuinely new user turn revives a cleared card. A file mtime bump from
                // compaction replay or hook traffic is not new work and must stay suppressed.
                if item.activityAt <= dismissedAt { continue }
                dismissedSessions[item.dismissalHandle] = nil
                dismissalsChanged = true
            }
            if let active = byID[item.id] {
                let age = now.timeIntervalSince(active.updatedAt)
                // Keep a waiting_approval alert alive while the watcher still sees the tool call
                // in flight, so stepping away for >2 minutes does not downgrade it to "working".
                let keepWaitingApproval = active.state == .waitingApproval
                    && item.state == .working
                    && age < Self.finishedItemTTL
                if age < Self.activeReportWindow || keepWaitingApproval {
                    var merged = active
                    if active.title == Self.defaultTaskTitle || active.title.isEmpty {
                        merged.title = item.title
                    }
                    // Inherit the watcher's stable conversation dismissal handle and user-turn clock
                    // so clearing a card during the active report window still sticks after compaction.
                    if merged.dismissKey == nil {
                        merged.dismissKey = item.dismissKey
                    }
                    merged.userActivityAt = max(active.activityAt, item.activityAt)
                    byID[item.id] = merged
                    continue
                }
            }
            byID[item.id] = item
        }
        if dismissalsChanged { persistDismissals() }
        let combined = sorted(Array(byID.values))
        if combined != tasks {
            tasks = combined
            syncTasksSnapshot()
        }
    }

    /// A reporter may re-send the same state right after the user cleared the card (the agent
    /// is still running the same step). Honour the dismissal briefly so the card does not
    /// flicker back, but let genuinely new progress through immediately.
    private static let reporterEchoWindow: TimeInterval = 5

    func upsertTask(_ item: AITaskItem) {
        // Respect per-tool tracking switches for active hook/MCP reports too.
        guard settings.isToolEnabled(item.tool) else { return }

        if let dismissedAt = dismissedSessions[item.dismissalHandle] {
            if item.activityAt <= dismissedAt.addingTimeInterval(Self.reporterEchoWindow) {
                return
            }
            dismissedSessions[item.dismissalHandle] = nil
            persistDismissals()
        }
        if let idx = tasks.firstIndex(where: { $0.id == item.id }) {
            let existing = tasks[idx]
            var next = item
            let existingHasRealTitle = !existing.title.isEmpty && existing.title != Self.defaultTaskTitle
            // An empty title means "keep the one already shown for this session".
            // Likewise, a follow-up hook turn with a stub prompt must not overwrite a real title.
            if next.title.isEmpty
                || (next.source == .hook && existingHasRealTitle && !SessionHeuristics.isSubstantiveOpening(next.title)) {
                next.title = existing.title
            }
            if next.dismissKey == nil {
                next.dismissKey = existing.dismissKey
            }
            tasks[idx] = next
        } else {
            var next = item
            if next.title.isEmpty {
                next.title = Self.defaultTaskTitle
            }
            tasks.insert(next, at: 0)
        }
        tasks = sorted(tasks)
        syncTasksSnapshot()
    }

    func sorted(_ items: [AITaskItem]) -> [AITaskItem] {
        items.sorted { lhs, rhs in
            let lp = priority(lhs.state)
            let rp = priority(rhs.state)
            if lp != rp { return lp < rp }
            return lhs.updatedAt > rhs.updatedAt
        }
    }

    /// Periodic cleanup so finished reports do not pile up and dead reporters do not stay "working".
    func evictStaleTasks() {
        let now = Date()
        var next = tasks
        next.removeAll { $0.source != .watch && isFinished($0.state) && now.timeIntervalSince($0.updatedAt) > Self.finishedItemTTL }
        for idx in next.indices where next[idx].source != .watch && !isFinished(next[idx].state)
            && now.timeIntervalSince(next[idx].updatedAt) > Self.finishedItemTTL {
            next[idx].state = .completed
            next[idx].detail = "已结束 · 长时间无更新"
        }
        guard next != tasks else { return }
        tasks = sorted(next)
        syncTasksSnapshot()
    }

    private func isFinished(_ state: AITaskState) -> Bool {
        state == .completed || state == .error || state == .idle
    }

    func removeTask(id: String) {
        // Remember the dismissal so the watcher does not re-add this session on its next scan.
        if let item = tasks.first(where: { $0.id == id }) {
            dismissedSessions[item.dismissalHandle] = item.activityAt
            pruneDismissals(now: Date())
            persistDismissals()
        }
        tasks.removeAll { $0.id == id }
        syncTasksSnapshot()
    }

    /// Agent-initiated removal (`clear_lock_status` or `SessionEnd`).
    /// Watcher/hook-backed sessions are recorded as dismissed so the passive scanner does not
    /// resurrect an ended session 3s later; pure MCP cards are simply removed so the same MCP
    /// process can immediately start a new task without hitting `reporterEchoWindow`.
    func removeTaskFromAgent(id: String) {
        if let item = tasks.first(where: { $0.id == id }), item.source != .mcp {
            dismissedSessions[item.dismissalHandle] = item.activityAt
            pruneDismissals(now: Date())
            persistDismissals()
        }
        tasks.removeAll { $0.id == id }
        syncTasksSnapshot()
    }

    /// Turns tracking for a tool on/off. Turning it off updates the watcher immediately and drops
    /// that tool's current cards, so the lock screen reflects the choice within one scan.
    func setTracking(_ enabled: Bool, for tool: AIToolKind) {
        // Tools the watcher can read are controlled through its scan filter. Tools it cannot read
        // depend entirely on injected MCP/hooks, so for them "tracking" IS the injection: without
        // it no card can appear, and a separate second switch only confused people.
        if !tool.supportsPassiveTracking {
            do {
                try AIToolIntegrator(mcpBinaryPath: AIToolIntegrator.resolveMCPBinaryPath())
                    .setConnected(enabled, for: tool)
            } catch {
                lastError = "\(tool.displayName) 配置失败: \(error.localizedDescription)"
                return
            }
        } else {
            var disabled = Set(settings.disabledTools)
            if enabled {
                disabled.remove(tool.rawValue)
            } else {
                disabled.insert(tool.rawValue)
            }
            settings.disabledTools = disabled.sorted()
            sessionWatcher?.updateDisabledTools(settings.disabledTools)
            if !enabled {
                tasks.removeAll { $0.tool == tool && $0.source == .watch }
                syncTasksSnapshot()
            }
        }
        // A reporter may have pushed a card for a tool just switched off; drop it too.
        if !enabled {
            tasks.removeAll { $0.tool == tool }
            syncTasksSnapshot()
        }
    }

    func isTrackingEnabled(_ tool: AIToolKind) -> Bool {
        if tool.supportsPassiveTracking {
            return settings.isToolEnabled(tool)
        }
        // For MCP-only tools the config injection is the source of truth, not disabledTools.
        return AIToolIntegrator(mcpBinaryPath: AIToolIntegrator.resolveMCPBinaryPath())
            .scan(tool: tool).isConnected
    }

    func clearCompletedTasks() {
        let now = Date()
        for item in tasks where item.state == .completed || item.state == .idle {
            dismissedSessions[item.dismissalHandle] = item.activityAt
        }
        pruneDismissals(now: now)
        persistDismissals()
        tasks.removeAll { $0.state == .completed || $0.state == .idle }
        syncTasksSnapshot()
    }

    /// Keeps the dismissal table from growing without bound on long-running installs.
    private func pruneDismissals(now: Date) {
        dismissedSessions = dismissedSessions.filter {
            now.timeIntervalSince($0.value) < Self.dismissedRetention
        }
    }

    func loadDemoTasks() {
        let now = Date()
        tasks = [
            AITaskItem(
                id: "demo-claude-1",
                tool: .claudeCode,
                title: "重构 OAuth 令牌刷新",
                detail: "等待审批 · Bash",
                state: .waitingApproval,
                updatedAt: now
            ),
            AITaskItem(
                id: "demo-claude-2",
                tool: .claudeCode,
                title: "修复锁屏时间格式",
                detail: "正在修改代码",
                state: .working,
                updatedAt: now.addingTimeInterval(-18)
            ),
            AITaskItem(
                id: "demo-codex-1",
                tool: .codex,
                title: "补齐支付回调测试",
                detail: "已完成",
                state: .completed,
                updatedAt: now.addingTimeInterval(-65)
            )
        ]
        syncTasksSnapshot()
    }

    private func priority(_ state: AITaskState) -> Int {
        switch state {
        case .waitingApproval: return 0
        case .working: return 1
        case .error: return 2
        case .completed: return 3
        case .idle: return 4
        }
    }

    func registerHotkey() {
        hotkeyManager.register(
            keyCode: settings.hotkeyKeyCode,
            modifiers: settings.hotkeyModifiers
        ) { [weak self] in
            Task { @MainActor in
                self?.toggleLock()
            }
        }
    }

    func toggleLock() {
        if isLocked {
            // Do not unlock via hotkey for security; bring unlock prompt to focus instead
            overlayController?.focusUnlockField()
        } else {
            lock()
        }
    }

    func lock() {
        guard !isLocked else { return }
        flushPendingSettingsSave()
        isLocked = true
        isAccessibilityTrusted = InputInterceptor.isAccessibilityTrusted

        applyWakeAssertion()
        isInputIntercepting = inputInterceptor.start()

        if overlayController == nil {
            overlayController = LockOverlayController(appState: self)
        }
        overlayController?.showLockScreens()
    }

    func unlock(withPassword password: String) -> Bool {
        guard store.verifyPassword(password) else {
            return false
        }
        performUnlock()
        return true
    }

    func unlockWithTouchID() async -> Bool {
        guard settings.enableTouchID else { return false }
        let ok = await authManager.authenticateWithTouchID()
        if ok {
            performUnlock()
        }
        return ok
    }

    func performUnlock() {
        guard isLocked else { return }
        isLocked = false
        isInputIntercepting = false
        inputInterceptor.stop()
        wakeController.release()
        overlayController?.hideLockScreens()
    }

    deinit {
        evictionTimer?.invalidate()
    }

    func setPassword(_ newPassword: String) {
        store.savePassword(newPassword)
        hasPassword = store.hasPassword
    }

    func refreshAccessibilityStatus() {
        isAccessibilityTrusted = InputInterceptor.isAccessibilityTrusted
    }

    func flushPendingSettingsSave() {
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        store.saveSettings(settings)
    }

    private func scheduleSettingsSave() {
        pendingSaveTask?.cancel()
        let snapshot = settings
        pendingSaveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self else { return }
            self.store.saveSettings(snapshot)
            self.pendingSaveTask = nil
        }
    }

    private func applyLiveSettingsIfNeeded(previous: DeskVeilSettings) {
        guard isLocked else { return }
        if settings.keepSystemAwake != previous.keepSystemAwake
            || settings.keepDisplayOn != previous.keepDisplayOn {
            applyWakeAssertion()
        }
        if settings.selectedTheme != previous.selectedTheme
            || settings.intensity(for: settings.selectedTheme) != previous.intensity(for: previous.selectedTheme) {
            overlayController?.updateBackdropBlur()
        }
    }

    private func applyWakeAssertion() {
        if !settings.keepSystemAwake {
            wakeController.acquire(.systemDefault)
        } else if settings.keepDisplayOn {
            wakeController.acquire(.displayAwake)
        } else {
            wakeController.acquire(.idleAwake)
        }
    }

    var waitingApprovalCount: Int {
        tasks.filter { $0.state == .waitingApproval }.count
    }

    var workingCount: Int {
        tasks.filter { $0.state == .working }.count
    }

    var completedCount: Int {
        tasks.filter { $0.state == .completed }.count
    }

    var errorCount: Int {
        tasks.filter { $0.state == .error }.count
    }

    var clearableCompletedCount: Int {
        tasks.filter { $0.state == .completed || $0.state == .idle }.count
    }

    static func relativeTimeText(from date: Date, now: Date = Date()) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(date)))
        if elapsed < 45 { return "刚刚" }
        if elapsed < 3600 { return "\(elapsed / 60)分钟前" }
        if elapsed < 86400 { return "\(elapsed / 3600)小时前" }
        return "\(elapsed / 86400)天前"
    }
}
