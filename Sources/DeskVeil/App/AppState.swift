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

    init() {
        let loaded = store.loadSettings()
        self.settings = loaded
        self.hasPassword = store.hasPassword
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
                    self?.removeTask(id: sessionId)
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
        watcher.start()
        self.sessionWatcher = watcher
    }

    private func mergeWatchedTasks(_ watched: [AITaskItem]) {
        // Keep manual/MCP/Hook tasks (non-watch-*) and replace watch-* items with fresh scan
        var combined = tasks.filter { !$0.id.hasPrefix("watch-") }
        combined.append(contentsOf: watched)
        combined.sort { lhs, rhs in
            let lp = priority(lhs.state)
            let rp = priority(rhs.state)
            if lp != rp { return lp < rp }
            return lhs.updatedAt > rhs.updatedAt
        }
        if combined != tasks {
            tasks = combined
            syncTasksSnapshot()
        }
    }

    func upsertTask(_ item: AITaskItem) {
        if let idx = tasks.firstIndex(where: { $0.id == item.id }) {
            tasks[idx] = item
        } else {
            tasks.insert(item, at: 0)
        }
        // Sort waitingApproval first, then working, then error, then completed
        tasks.sort { lhs, rhs in
            priority(lhs.state) < priority(rhs.state)
        }
        syncTasksSnapshot()
    }

    func removeTask(id: String) {
        tasks.removeAll { $0.id == id }
        syncTasksSnapshot()
    }

    func clearCompletedTasks() {
        tasks.removeAll { $0.state == .completed || $0.state == .idle }
        syncTasksSnapshot()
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
        _ = inputInterceptor.start()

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
        inputInterceptor.stop()
        wakeController.release()
        overlayController?.hideLockScreens()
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
}
