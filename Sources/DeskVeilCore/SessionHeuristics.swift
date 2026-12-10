import Foundation

/// Pure, side-effect-free heuristics used by the local session watcher.
///
/// They live in DeskVeilCore (rather than next to the file-walking code) so they can be
/// unit-tested without touching the user's real agent logs.
public enum SessionHeuristics {
    /// How many sessions the lock screen keeps overall, across all agents.
    public static let maxWatchedItems = 8

    /// Sort weight for a watched session: things needing attention float to the top.
    public static func watchPriority(_ state: AITaskState) -> Int {
        switch state {
        case .waitingApproval: return 0
        case .working: return 1
        case .error: return 2
        case .idle: return 3
        case .completed: return 4
        }
    }

    // MARK: - Title cleaning

    /// Prefixes that mean "this text is injected context, not something the user typed".
    private static let titleNoisePrefixes = [
        "{", "[",
        "# AGENTS.md", "<INSTRUCTIONS>", "<app-context>", "<USER_REQUEST>",
        "<external_system_instructions>", "<current_turn>", "<user_query>",
        "You are a skill selection assistant",
        "Extract memories from this conversation",
        "You are an artifact extractor",
        "The following information describes",
        "<command-name>", "Caveat: The messages below",
        "This session is being continued",
        "The user stepped away",
        "The user changed the approval policy",
        "Time sampled",
        "Your task is to create a",
    ]

    /// Slash commands are not conversation titles (`/model`, `/clear`); neither are bare
    /// one-word commands. A title needs to say something about the work.
    private static let commandTitles: Set<String> = [
        "/model", "/clear", "/compact", "/help", "/resume", "/init", "/login", "/logout",
        "/review", "/cost", "/status", "/config", "/quit", "/exit", "/continue",
    ]

    /// Returns a display-safe title, or nil when the text is injected boilerplate.
    public static func cleanSessionTitle(_ raw: String, limit: Int = 44) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count >= 2,
              !titleNoisePrefixes.contains(where: { text.hasPrefix($0) }),
              !commandTitles.contains(text.lowercased()) else {
            return nil
        }
        // A URL makes a poor title: keep the host so the card still says something useful.
        if let urlRange = text.range(of: "https?://\\S+", options: .regularExpression) {
            let url = String(text[urlRange])
            if text.trimmingCharacters(in: .whitespacesAndNewlines) == url {
                if let host = URL(string: url)?.host { text = host }
            }
        }
        let single = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return single.count > limit ? String(single.prefix(limit - 2)) + "…" : single
    }

    // MARK: - Codex

    /// Codex writes an authoritative lifecycle pair into its rollout log:
    /// `event_msg → task_started` when a turn begins and `task_complete` (or `turn_aborted`)
    /// when it ends. Whichever appears last decides the state, so a long-running command no
    /// longer flips to "completed" merely because the file went quiet for 20 seconds.
    /// Falls back to a short idle window only when the log carries no lifecycle event at all.
    public static func inferCodexState(tailLines: [String], age: TimeInterval) -> (AITaskState, String) {
        var lastBoundary: String?
        var lastTool: String?
        for line in tailLines {
            if line.contains("\"type\":\"task_started\"") {
                lastBoundary = "started"
            } else if line.contains("\"type\":\"task_complete\"") || line.contains("\"type\":\"turn_aborted\"") {
                lastBoundary = "complete"
            } else if line.contains("\"type\":\"function_call\""),
                      let name = extractQuotedValue(after: "\"name\":\"", in: line) {
                lastTool = name
            }
        }
        switch lastBoundary {
        case "started":
            if let tool = lastTool {
                return (.working, age > 45 ? "正在执行 · \(tool) · \(Int(age)) 秒" : "正在执行 · \(tool)")
            }
            return (.working, "正在推理中...")
        case "complete":
            return (.completed, "已完成")
        default:
            return age < 20 ? (.working, "正在执行代码任务") : (.completed, "已完成")
        }
    }

    // MARK: - Claude Code

    /// What Claude Code's transcript says about the newest turn.
    public struct ClaudeTurnState: Equatable, Sendable {
        /// A tool call was issued and its result has not been written yet.
        public let pendingTool: String?
        /// The last real assistant message finished its turn (`stop_reason == end_turn`).
        public let endedTurn: Bool
        /// The user submitted a prompt after the last assistant turn (a new turn is starting).
        public let awaitingAssistant: Bool

        public init(pendingTool: String? = nil, endedTurn: Bool = false, awaitingAssistant: Bool = false) {
            self.pendingTool = pendingTool
            self.endedTurn = endedTurn
            self.awaitingAssistant = awaitingAssistant
        }
    }

    /// Parses a Claude Code transcript tail into a turn state.
    ///
    /// This must look at the **top-level record type**, not at the text of a line. Claude Code
    /// writes auxiliary records such as `api-request-blob` and `api-request` that embed a *copy*
    /// of an earlier assistant message — including its `tool_use` blocks and `stop_reason`. A
    /// naive substring scan finds those copies and concludes a tool is still running, so a
    /// finished session stays "working" forever. Only top-level `assistant` / `user` records
    /// describe the real conversation.
    public static func claudeTurnState(tailLines: [String]) -> ClaudeTurnState {
        var pending: [String: String] = [:]   // tool_use id → tool name
        var endedTurn = false
        var awaitingAssistant = false

        for line in tailLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String,
                  let message = root["message"] as? [String: Any] else {
                continue
            }
            let content = message["content"] as? [[String: Any]] ?? []
            switch type {
            case "assistant":
                for block in content {
                    switch block["type"] as? String {
                    case "tool_use":
                        if let id = block["id"] as? String {
                            pending[id] = block["name"] as? String ?? "工具"
                        }
                    default:
                        break
                    }
                }
                if let stop = message["stop_reason"] as? String {
                    switch stop {
                    case "end_turn":
                        endedTurn = true
                        awaitingAssistant = false
                    case "tool_use":
                        endedTurn = false
                    default:
                        break
                    }
                }
            case "user":
                var answeredTool = false
                for block in content where block["type"] as? String == "tool_result" {
                    if let id = block["tool_use_id"] as? String {
                        pending[id] = nil
                        answeredTool = true
                    }
                }
                // A user record that is not a tool result is a fresh human prompt.
                if !answeredTool {
                    endedTurn = false
                    awaitingAssistant = true
                }
            default:
                // api-request / api-request-blob / cost-state / file-history-snapshot …
                // are bookkeeping, not conversation. Ignoring them is the whole point.
                continue
            }
        }
        // Preserve insertion order so the most recently issued pending call wins.
        let pendingName = pending.isEmpty ? nil : Array(pending.values).last
        return ClaudeTurnState(
            pendingTool: pendingName,
            endedTurn: endedTurn,
            awaitingAssistant: awaitingAssistant
        )
    }

    /// Turns a parsed transcript state into a card state.
    public static func claudeState(
        turn: ClaudeTurnState,
        age: TimeInterval
    ) -> (AITaskState, String) {
        if let tool = turn.pendingTool {
            // A tool call without its result is genuinely in flight: a long command, a slow
            // network call, a background task. It is NOT proof of an approval prompt — only an
            // explicit hook/MCP `waiting` report may claim that.
            return (.working, age > 45 ? "正在执行 · \(tool) · \(Int(age)) 秒" : "正在执行 · \(tool)")
        }
        if turn.awaitingAssistant {
            return (.working, age > 45 ? "正在推理中 · \(Int(age)) 秒" : "正在推理中...")
        }
        if turn.endedTurn {
            return (.completed, "已完成")
        }
        return age < 20 ? (.working, "正在处理中...") : (.completed, "已完成")
    }

    // MARK: - Antigravity

    /// One row of Antigravity's `conversation_summaries` table.
    public struct AntigravitySummary: Equatable, Sendable {
        public let id: String
        public let title: String
        public let status: String
        public let notFullyIdle: Bool
        public let killed: Bool
        public let lastModified: Date

        public init(
            id: String, title: String, status: String,
            notFullyIdle: Bool, killed: Bool, lastModified: Date
        ) {
            self.id = id
            self.title = title
            self.status = status
            self.notFullyIdle = notFullyIdle
            self.killed = killed
            self.lastModified = lastModified
        }
    }

    public static let antigravityIdleStatus = "CASCADE_RUN_STATUS_IDLE"

    /// A run marked active but untouched for this long is treated as dead (daemon killed).
    public static let antigravityStaleRunWindow: TimeInterval = 15 * 60

    /// Antigravity's own run status. `CASCADE_RUN_STATUS_IDLE` means no run is in flight;
    /// anything else is an active run, refined by `not_fully_idle` / `killed`.
    public static func antigravityState(
        for summary: AntigravitySummary,
        now: Date
    ) -> (AITaskState, String) {
        if summary.killed { return (.completed, "已中止") }
        let idle = summary.status == antigravityIdleStatus
        if idle && !summary.notFullyIdle {
            return (.completed, "已完成")
        }
        if now.timeIntervalSince(summary.lastModified) > antigravityStaleRunWindow {
            return (.completed, "已完成 · 长时间无更新")
        }
        return (.working, "正在执行任务")
    }

    // MARK: - Alma

    /// `isGenerating` comes from a live Alma API response, so Alma itself is running when we see
    /// it — the flag is trustworthy. The one gap is a wedged turn that never finishes, so a very
    /// stale flag is degraded to "finished". This window must stay generous: a single long
    /// assistant turn legitimately writes no thread update for many minutes, and a short window
    /// would mislabel real work as finished.
    public static let almaGeneratingStaleWindow: TimeInterval = 30 * 60

    public static func almaState(
        isGenerating: Bool,
        updatedAt: Date,
        now: Date
    ) -> (AITaskState, String) {
        guard isGenerating else { return (.completed, "已完成") }
        if now.timeIntervalSince(updatedAt) > almaGeneratingStaleWindow {
            return (.completed, "已完成 · 长时间无更新")
        }
        return (.working, "正在生成回复")
    }

    // MARK: - Helpers

    /// Extracts the value of `"key":"value"` given a marker such as `"name":"`.
    public static func extractQuotedValue(after marker: String, in line: String) -> String? {
        guard let start = line.range(of: marker)?.upperBound else { return nil }
        guard let end = line[start...].firstIndex(of: "\"") else { return nil }
        return String(line[start..<end])
    }

    /// SQLite text dates look like `2026-12-10 04:36:15.008988+00:00`: a space separator and a
    /// 6-digit fraction, both of which plain ISO8601 parsing rejects.
    public static func parseSQLiteDate(
        _ raw: String,
        parser: ISO8601DateFormatter
    ) -> Date? {
        guard !raw.isEmpty else { return nil }
        let iso = raw.replacingOccurrences(of: " ", with: "T")
        if let date = parser.date(from: iso) { return date }
        // Trim fractional seconds to 3 digits, which ISO8601DateFormatter accepts.
        guard let dot = iso.firstIndex(of: ".") else { return nil }
        let head = iso[..<dot]
        let tail = iso[iso.index(after: dot)...]
        guard let tzStart = tail.firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) else {
            return nil
        }
        let fraction = tail[..<tzStart].prefix(3)
        let tz = tail[tzStart...]
        return parser.date(from: "\(head).\(fraction)\(tz)")
    }
}
