import Foundation

public enum LockTheme: String, CaseIterable, Codable, Identifiable, Sendable {
    case midnightRidge
    case amberTwilight
    case celadonRipple
    case frostedGlass
    case pureTransparent
    case customWallpaper

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .midnightRidge: return "午夜山脊"
        case .amberTwilight: return "琥珀暮光"
        case .celadonRipple: return "青瓷微澜"
        case .frostedGlass: return "磨砂玻璃"
        case .pureTransparent: return "透明"
        case .customWallpaper: return "自定义壁纸"
        }
    }

    public var defaultIntensity: Double {
        switch self {
        case .midnightRidge: return 0.94
        case .amberTwilight: return 0.94
        case .celadonRipple: return 0.94
        case .frostedGlass: return 0.55
        case .pureTransparent: return 0.95 // 95% transparent (very clear terminal view)
        case .customWallpaper: return 0.95
        }
    }

    public var intensityLabel: String {
        switch self {
        case .frostedGlass: return "磨砂程度"
        case .pureTransparent: return "透明程度"
        default: return "不透明度"
        }
    }
}

public enum AITaskState: String, Codable, Sendable {
    case working
    case waitingApproval = "waiting_approval"
    case completed
    case error
    case idle

    public var displayLabel: String {
        switch self {
        case .working: return "正在执行"
        case .waitingApproval: return "等待审批"
        case .completed: return "已完成"
        case .error: return "执行异常"
        case .idle: return "空闲"
        }
    }
}

public enum AIToolKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case claudeCode = "claude-code"
    case codex = "codex"
    case antigravity = "antigravity"
    case cursor = "cursor"
    case geminiCLI = "gemini-cli"
    case openCode = "opencode"
    case kimiCode = "kimi-code"
    case dsh = "dsh"
    case alma = "alma"
    case mcp = "mcp"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        case .antigravity: return "Antigravity"
        case .cursor: return "Cursor"
        case .geminiCLI: return "Gemini CLI"
        case .openCode: return "OpenCode"
        case .kimiCode: return "Kimi Code"
        case .dsh: return "DeepSeek Harness"
        case .alma: return "Alma"
        case .mcp: return "MCP 助手"
        }
    }

    /// Whether DeskVeil can discover this tool's sessions from local files or its own database,
    /// with no configuration. Such tools work out of the box; injecting hooks/MCP only refines the
    /// status detail shown on the lock screen.
    public var supportsPassiveTracking: Bool {
        switch self {
        case .claudeCode, .codex, .antigravity, .dsh, .alma: return true
        case .cursor, .geminiCLI, .openCode, .kimiCode, .mcp: return false
        }
    }

    public var symbolName: String {
        switch self {
        case .claudeCode: return "sparkles"
        case .codex: return "terminal.fill"
        case .antigravity: return "atom"
        case .cursor: return "cursorarrow.rays"
        case .geminiCLI: return "wand.and.stars"
        case .openCode: return "chevron.left.forwardslash.chevron.right"
        case .kimiCode: return "moon.stars.fill"
        case .dsh: return "desktopcomputer"
        case .alma: return "bubble.left.and.bubble.right.fill"
        case .mcp: return "cpu.fill"
        }
    }
}

/// Origin of a lock-screen task item.
public enum AITaskSource: String, Codable, Sendable {
    /// Derived passively from an agent's local session files.
    case watch
    /// Reported by a lifecycle hook (`deskveil-mcp hook`).
    case hook
    /// Reported through the MCP server or the CLI verbs.
    case mcp
}

public struct AITaskItem: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var tool: AIToolKind
    public var title: String
    public var detail: String
    public var state: AITaskState
    public var updatedAt: Date
    /// Where the item came from. `watch` items are re-derived by LocalAISessionWatcher on every
    /// scan; anything else (`hook`, `mcp`, nil) is an active report from an agent and wins over
    /// passive inference for a short window after it was last seen.
    public var source: AITaskSource?
    /// Stable handle for "this conversation", used to remember a dismissal.
    ///
    /// `id` cannot serve: several transcripts of one conversation collapse onto a single card, and
    /// whichever transcript is newest supplies the id, so the id changes between scans. A dismissal
    /// remembered by `id` therefore stops matching and the card the user cleared comes back. The
    /// key names the conversation itself, so it survives that hand-over.
    public var dismissKey: String?

    /// What a dismissal should be remembered against.
    public var dismissalHandle: String { dismissKey ?? id }
    /// When the user last actually said something in this conversation.
    ///
    /// `updatedAt` is the transcript's write time, which also moves on compaction replays and
    /// background hook traffic — none of which is the user starting new work. A cleared card must
    /// only come back when there is genuinely new user input, so this is the clock used for that
    /// decision. Falls back to `updatedAt` for sources that carry no per-turn timestamp.
    public var userActivityAt: Date?

    /// The clock that decides whether a cleared conversation has been resumed.
    public var activityAt: Date { userActivityAt ?? updatedAt }

    /// `dismissKey` and `userActivityAt` are internal bookkeeping; `/api/status` keeps its shape.
    private enum CodingKeys: String, CodingKey {
        case id, tool, title, detail, state, updatedAt, source
    }

    public init(
        id: String,
        tool: AIToolKind,
        title: String,
        detail: String,
        state: AITaskState,
        updatedAt: Date = Date(),
        source: AITaskSource? = nil,
        dismissKey: String? = nil,
        userActivityAt: Date? = nil
    ) {
        self.id = id
        self.tool = tool
        self.title = title
        self.detail = detail
        self.state = state
        self.updatedAt = updatedAt
        self.source = source
        self.dismissKey = dismissKey
        self.userActivityAt = userActivityAt
    }
}

public struct AIStatusPayload: Codable, Sendable {
    public var sessionId: String
    public var tool: String
    /// Empty string means "keep the existing title for this session".
    public var title: String
    public var detail: String
    public var state: String
    public var source: String?

    public init(sessionId: String, tool: String, title: String, detail: String, state: String, source: String? = nil) {
        self.sessionId = sessionId
        self.tool = tool
        self.title = title
        self.detail = detail
        self.state = state
        self.source = source
    }

    public func toTaskItem() -> AITaskItem {
        let resolvedTool = AIToolKind(rawValue: tool.lowercased()) ?? .mcp
        let resolvedState = AITaskState(rawValue: state.lowercased()) ?? .working
        return AITaskItem(
            id: sessionId,
            tool: resolvedTool,
            title: title,
            detail: detail,
            state: resolvedState,
            updatedAt: Date(),
            source: source.flatMap(AITaskSource.init(rawValue:))
        )
    }
}

public struct DeskVeilSettings: Codable, Equatable, Sendable {
    public var selectedTheme: LockTheme
    public var themeIntensities: [String: Double]
    public var customWallpaperPath: String?
    public var minimalLockMode: Bool
    public var showAIProgress: Bool
    public var hideTaskTitles: Bool
    public var keepSystemAwake: Bool
    public var keepDisplayOn: Bool
    public var enableTouchID: Bool
    public var hotkeyKeyCode: UInt32
    public var hotkeyModifiers: UInt32
    public var statusServerPort: UInt16
    /// Tools the user has switched off. The watcher skips these entirely, so no card from them
    /// ever reaches the lock screen. Empty means track everything (the default).
    public var disabledTools: [String]

    public static let defaultPort: UInt16 = 47831

    public func isToolEnabled(_ tool: AIToolKind) -> Bool {
        !disabledTools.contains(tool.rawValue)
    }

    public init(
        selectedTheme: LockTheme = .frostedGlass,
        themeIntensities: [String: Double] = [:],
        customWallpaperPath: String? = nil,
        minimalLockMode: Bool = true,
        showAIProgress: Bool = true,
        hideTaskTitles: Bool = false,
        keepSystemAwake: Bool = true,
        keepDisplayOn: Bool = true,
        enableTouchID: Bool = true,
        hotkeyKeyCode: UInt32 = 37, // 'L'
        hotkeyModifiers: UInt32 = 768, // cmdKey (256) | shiftKey (512)
        statusServerPort: UInt16 = DeskVeilSettings.defaultPort,
        disabledTools: [String] = []
    ) {
        self.selectedTheme = selectedTheme
        self.themeIntensities = themeIntensities
        self.customWallpaperPath = customWallpaperPath
        self.minimalLockMode = minimalLockMode
        self.showAIProgress = showAIProgress
        self.hideTaskTitles = hideTaskTitles
        self.keepSystemAwake = keepSystemAwake
        self.keepDisplayOn = keepDisplayOn
        self.enableTouchID = enableTouchID
        self.hotkeyKeyCode = hotkeyKeyCode
        self.hotkeyModifiers = hotkeyModifiers
        self.statusServerPort = statusServerPort
        self.disabledTools = disabledTools
    }

    /// Backward-compatible decoder: missing keys from older persisted versions fall back to
    /// defaults instead of discarding the user's entire settings dictionary.
    public init(from decoder: Decoder) throws {
        let defaults = DeskVeilSettings()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.selectedTheme = try c.decodeIfPresent(LockTheme.self, forKey: .selectedTheme) ?? defaults.selectedTheme
        self.themeIntensities = try c.decodeIfPresent([String: Double].self, forKey: .themeIntensities) ?? defaults.themeIntensities
        self.customWallpaperPath = try c.decodeIfPresent(String.self, forKey: .customWallpaperPath) ?? defaults.customWallpaperPath
        self.minimalLockMode = try c.decodeIfPresent(Bool.self, forKey: .minimalLockMode) ?? defaults.minimalLockMode
        self.showAIProgress = try c.decodeIfPresent(Bool.self, forKey: .showAIProgress) ?? defaults.showAIProgress
        self.hideTaskTitles = try c.decodeIfPresent(Bool.self, forKey: .hideTaskTitles) ?? defaults.hideTaskTitles
        self.keepSystemAwake = try c.decodeIfPresent(Bool.self, forKey: .keepSystemAwake) ?? defaults.keepSystemAwake
        self.keepDisplayOn = try c.decodeIfPresent(Bool.self, forKey: .keepDisplayOn) ?? defaults.keepDisplayOn
        self.enableTouchID = try c.decodeIfPresent(Bool.self, forKey: .enableTouchID) ?? defaults.enableTouchID
        self.hotkeyKeyCode = try c.decodeIfPresent(UInt32.self, forKey: .hotkeyKeyCode) ?? defaults.hotkeyKeyCode
        self.hotkeyModifiers = try c.decodeIfPresent(UInt32.self, forKey: .hotkeyModifiers) ?? defaults.hotkeyModifiers
        self.statusServerPort = try c.decodeIfPresent(UInt16.self, forKey: .statusServerPort) ?? defaults.statusServerPort
        self.disabledTools = try c.decodeIfPresent([String].self, forKey: .disabledTools) ?? defaults.disabledTools
    }

    public func intensity(for theme: LockTheme) -> Double {
        themeIntensities[theme.rawValue] ?? theme.defaultIntensity
    }

    public mutating func setIntensity(_ value: Double, for theme: LockTheme) {
        themeIntensities[theme.rawValue] = min(max(value, 0.0), 1.0)
    }
}
