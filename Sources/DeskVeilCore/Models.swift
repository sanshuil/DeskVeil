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

    public init(
        id: String,
        tool: AIToolKind,
        title: String,
        detail: String,
        state: AITaskState,
        updatedAt: Date = Date(),
        source: AITaskSource? = nil
    ) {
        self.id = id
        self.tool = tool
        self.title = title
        self.detail = detail
        self.state = state
        self.updatedAt = updatedAt
        self.source = source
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

    public static let defaultPort: UInt16 = 47831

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
        statusServerPort: UInt16 = DeskVeilSettings.defaultPort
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
    }

    public func intensity(for theme: LockTheme) -> Double {
        themeIntensities[theme.rawValue] ?? theme.defaultIntensity
    }

    public mutating func setIntensity(_ value: Double, for theme: LockTheme) {
        themeIntensities[theme.rawValue] = min(max(value, 0.0), 1.0)
    }
}
