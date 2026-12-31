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

    // MARK: - Claude Code projects

    /// Whether a `~/.claude/projects` folder belongs to a tool-spawned run rather than a session
    /// the owner opened.
    ///
    /// Helpers such as magpie run `claude -p` inside a scratch directory under
    /// `/private/var/folders/…/T/`. Claude Code records that path as the project folder, so the
    /// encoded name carries `-private-var-folders-`. Those runs are internal plumbing whose
    /// sessions have throwaway titles, and they must never reach the lock screen.
    public static func isToolSpawnedClaudeProject(_ encodedName: String) -> Bool {
        let lowered = encodedName.lowercased()
        if lowered.hasPrefix("-private-var-")
            || lowered.hasPrefix("-private-tmp-")
            || lowered.hasPrefix("-var-folders-")
            || lowered.hasPrefix("-tmp-") {
            return true
        }
        // Orca scheduled bots live under ~/.orca/bots/*. Claude Code encodes that path as
        // `-Users-<user>--orca-bots-<name>`. They are automation, not sessions the owner started,
        // and their injected instructions ("Look around: find what is waiting on you…") make
        // useless, permanently-working cards. The double dash before `orca-bots` is the marker.
        return lowered.contains("--orca-bots-")
    }

    // MARK: - Codex

    /// Identity of a Codex conversation, read from the rollout log's `session_meta` record.
    public struct CodexSessionMeta: Equatable, Sendable {
        /// The thread the rollout belongs to. Every rollout of one conversation repeats it, so it
        /// identifies the conversation even when the file names differ.
        public let threadID: String
        /// `parent_thread_id` when the rollout continues an earlier thread.
        public let parentThreadID: String?

        public init(threadID: String, parentThreadID: String?) {
            self.threadID = threadID
            self.parentThreadID = parentThreadID
        }

        /// Key that collapses every rollout of one conversation onto a single card.
        ///
        /// Codex writes one rollout file per resumption (`rollout-<time>-<uuid>.jsonl`) but keeps
        /// `session_id` pointing at the original thread and records the resumed thread as
        /// `parent_thread_id`, so following that pointer is what identifies the conversation.
        public var conversationKey: String { parentThreadID ?? threadID }
    }

    /// Reads the `session_meta` record Codex writes as the first line of every rollout.
    ///
    /// - Parameter headLines: Leading rollout records (whole lines, see `LeadingLineReader`).
    /// - Returns: The conversation identity, or nil when the file is not a Codex rollout.
    public static func codexSessionMeta(headLines: [String]) -> CodexSessionMeta? {
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "session_meta",
                  let payload = root["payload"] as? [String: Any],
                  let threadID = payload["session_id"] as? String, !threadID.isEmpty else {
                continue
            }
            let parent = payload["parent_thread_id"] as? String
            return CodexSessionMeta(
                threadID: threadID,
                parentThreadID: (parent?.isEmpty ?? true) ? nil : parent
            )
        }
        return nil
    }

    /// Extracts the first clean user request from a Codex rollout's leading JSONL records,
    /// skipping `developer`/`system` instructions and handling escaped quotes properly.
    public static func codexFirstUserPrompt(headLines: [String]) -> String? {
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else {
                continue
            }
            if type == "event_msg",
               let payload = root["payload"] as? [String: Any],
               payload["type"] as? String == "user_message",
               let msg = payload["message"] as? String,
               let cleaned = cleanSessionTitle(msg) {
                return cleaned
            }
            if type == "response_item",
               let payload = root["payload"] as? [String: Any],
               payload["role"] as? String == "user" {
                if let content = payload["content"] as? [[String: Any]] {
                    for part in content {
                        if let text = part["text"] as? String,
                           let cleaned = cleanSessionTitle(text) {
                            return cleaned
                        }
                    }
                } else if let text = payload["content"] as? String,
                          let cleaned = cleanSessionTitle(text) {
                    return cleaned
                }
            }
        }
        return nil
    }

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
        var pendingOrder: [String] = []       // deterministic insertion order for parallel tool calls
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
                            if pending[id] == nil {
                                pendingOrder.append(id)
                            }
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
        // Preserve insertion order so the most recently issued still-pending call wins deterministically.
        let pendingName = pendingOrder.reversed().compactMap { pending[$0] }.first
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

    /// Identity of a Claude Code session's conversation, independent of the file it lives in.
    ///
    /// Compacting a session makes Claude Code start a new transcript file that replays the same
    /// history: the records carry the **same `uuid` chain** but live under a different
    /// `sessionId`. Two such files therefore describe one conversation, and showing both would
    /// put the same work on the lock screen twice. The first record's `uuid` identifies the
    /// conversation itself, so files sharing it are collapsed.
    public static func claudeConversationKey(headLines: [String]) -> String? {
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "user" || type == "assistant",
                  let uuid = root["uuid"] as? String, !uuid.isEmpty else {
                continue
            }
            return uuid
        }
        return nil
    }

    /// Turns one raw Claude Code prompt-history entry into a displayable session title.
    ///
    /// A `display` value is not always just what the user typed: Claude Code appends the ambient
    /// context it injected alongside that prompt (`<system-reminder>…`), so the raw string can
    /// carry hundreds of characters of instructions after a perfectly good title. Slash-command
    /// output and background prompts are not user requests at all and yield no title.
    public static func cleanPromptTitle(_ raw: String) -> String? {
        let noisePrefixes = [
            "<", "[Image", "The user stepped away", "The user changed the approval policy",
            "Time sampled", "Your task is to create a", "This session is being continued",
            "Caveat: The messages below", "[Request interrupted", "The following information",
            "SUGGESTION MODE", "[SUGGESTION MODE",
            // Tool traffic shows up as a human turn inside a replayed history block.
            "[tool result", "[tool call", "[tool_use", "Tool result", "Tool call",
            "Another Claude session sent a message", "[Request interrupted by user]",
            // Injected instruction preambles. They reach us without a leading "<" once the block
            // markers have been stripped, so they need explicit prefixes of their own.
            "The following is the user's", "The following is the user’s",
            "Contents of /", "# 全局用户指令", "Codebase and user instructions",
        ]
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        // Injected blocks usually come first and the user's own words follow them, so drop
        // everything up to and including the last closing marker before trimming the rest.
        if let lastClose = text.range(of: "</system-reminder>", options: .backwards) {
            text = String(text[lastClose.upperBound...])
        } else if let lastClose = text.range(of: "</local-command-stdout>", options: .backwards) {
            text = String(text[lastClose.upperBound...])
        }
        // Keep only what precedes any injected block that still follows.
        for marker in ["<system-reminder", "<local-command", "<conversation_history", "<command-name"] {
            if let range = text.range(of: marker) {
                text = String(text[text.startIndex..<range.lowerBound])
            }
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !noisePrefixes.contains(where: { text.hasPrefix($0) }) else { return nil }
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        // Trim punctuation left dangling by the cut, so a title never ends on a stray comma.
        text = text.trimmingCharacters(in: CharacterSet(charactersIn: " ,，、;；:：-—"))
        guard !text.isEmpty else { return nil }
        if text.count > 42 { text = String(text.prefix(40)) + "…" }
        return text
    }

    /// Reads Claude Code's own AI-generated session title from a transcript's leading records.
    ///
    /// Recent Claude Code versions write a small `{"type":"ai-title","aiTitle":…,"sessionId":…}`
    /// record. It is a summarised title, so it beats any raw opening prompt — which is often
    /// truncated, mid-thought, or unrelated to what the session ended up doing.
    public static func claudeAITitle(headLines: [String]) -> String? {
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "ai-title",
                  let title = root["aiTitle"] as? String else {
                continue
            }
            let cleaned = title.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty { return cleaned }
        }
        return nil
    }

    /// Whether two transcripts are two views of one conversation, judged from how they open.
    ///
    /// The tail match (see `claudeTailsBelongTogether`) only holds while both copies are being
    /// written. Once one file moves ahead, the endings differ and the tie is lost — but a compacted
    /// transcript replays the conversation *from its start*, so the openings keep overlapping.
    ///
    /// - Parameters:
    ///   - lhs: Opening user turns of one transcript (see `claudeOpeningTurns`).
    ///   - rhs: Opening user turns of the other.
    /// - Returns: True when one transcript's opening is quoted by the other.
    public static func claudeOpeningsBelongTogether(_ lhs: [String], _ rhs: [String]) -> Bool {
        guard min(lhs.count, rhs.count) >= 2 else { return false }
        let overlap = Set(lhs).intersection(rhs).count
        // Two independent sessions can share their first prompt, never two of them.
        return overlap >= 2
    }

    /// The conversation's own opening turns, taken from a transcript's leading records.
    ///
    /// A compacted transcript starts by replaying the conversation, so its quoted human turns are
    /// the original opening — which is exactly what makes it recognisable.
    ///
    /// - Parameter headLines: Leading transcript records (whole lines).
    /// - Returns: Up to `limit` substantive opening user turns.
    public static func claudeOpeningTurns(headLines: [String], limit: Int = 4) -> [String] {
        var turns: [String] = []
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "user",
                  let message = root["message"] as? [String: Any] else {
                continue
            }
            let raw: String
            if let text = message["content"] as? String {
                raw = text
            } else if let parts = message["content"] as? [[String: Any]] {
                guard let text = parts.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
                    continue
                }
                raw = text
            } else {
                continue
            }
            let candidates = raw.hasPrefix("<conversation_history>") ? conversationHistoryTurns(raw) : [raw]
            for candidate in candidates {
                guard let cleaned = cleanPromptTitle(candidate), isSubstantiveOpening(cleaned) else { continue }
                turns.append(cleaned)
                if turns.count >= limit { return turns }
            }
        }
        return turns
    }

    /// One user turn read from the end of a transcript, used to recognise the same conversation.
    public struct ClaudeTailTurn: Equatable, Sendable {
        public let text: String
        public let timestamp: Date?

        public init(text: String, timestamp: Date?) {
            self.text = text
            self.timestamp = timestamp
        }
    }

    /// Whether two transcripts are two views of one conversation, judged from how they end.
    ///
    /// Compaction can rewrite a transcript with brand-new `uuid`s, so nothing structural ties the
    /// two files together. What does: Claude Code writes the *same* trailing user turns into both,
    /// seconds apart. Comparing openings does not work — a compacted file's first turns are a
    /// replay of the middle of the original — but the last turn is the live edge of the
    /// conversation and lands in both.
    ///
    /// - Parameters:
    ///   - lhs: Trailing user turns of one transcript, newest last.
    ///   - rhs: Trailing user turns of the other.
    ///   - maxGap: How far apart the same turn may be recorded in the two files.
    /// - Returns: True when the transcripts are the same conversation.
    public static func claudeTailsBelongTogether(
        _ lhs: [ClaudeTailTurn],
        _ rhs: [ClaudeTailTurn],
        maxGap: TimeInterval = 60
    ) -> Bool {
        guard let lastA = lhs.last, let lastB = rhs.last else { return false }
        // The live edge must agree; anything less is two sessions that merely share a prompt.
        guard lastA.text == lastB.text else { return false }
        // When both files carry timestamps, they must describe the same moment.
        if let ta = lastA.timestamp, let tb = lastB.timestamp, abs(ta.timeIntervalSince(tb)) > maxGap {
            return false
        }
        // A single shared one-word turn is weak evidence; demand a second agreeing turn when the
        // previous turns differ, which is what a real dual-write always provides.
        let previousA = lhs.dropLast().last
        let previousB = rhs.dropLast().last
        if let previousA, let previousB, previousA.text == previousB.text { return true }
        return lastA.text.count >= 12
    }

    /// When the user last actually spoke in a transcript.
    ///
    /// Compaction replays and background hooks keep writing to a file without the user typing
    /// anything new, so the file's mtime is not a reliable signal for "did the user resume this".
    /// This reads the timestamp of the last genuine user turn instead.
    ///
    /// - Parameter tailLines: The tail window of a transcript (whole lines).
    /// - Returns: The last user turn's timestamp, or nil when the tail holds none.
    public static func claudeLastUserTurnAt(tailLines: [String]) -> Date? {
        var last: Date?
        for line in tailLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "user",
                  let timestamp = claudeTimestamp(root["timestamp"]) else {
                continue
            }
            if last == nil || timestamp > last! { last = timestamp }
        }
        return last
    }

    /// Reads the trailing user turns of a transcript for conversation matching.
    ///
    /// - Parameter tailLines: The tail window of a transcript (whole lines).
    /// - Returns: Up to `limit` user turns, newest last.
    public static func claudeTailTurns(tailLines: [String], limit: Int = 3) -> [ClaudeTailTurn] {
        var turns: [ClaudeTailTurn] = []
        for line in tailLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "user",
                  let message = root["message"] as? [String: Any] else {
                continue
            }
            let raw: String
            if let text = message["content"] as? String {
                raw = text
            } else if let parts = message["content"] as? [[String: Any]] {
                guard let text = parts.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
                    continue
                }
                raw = text
            } else {
                continue
            }
            guard let cleaned = cleanPromptTitle(raw) else { continue }
            turns.append(ClaudeTailTurn(text: cleaned, timestamp: claudeTimestamp(root["timestamp"])))
        }
        return Array(turns.suffix(limit))
    }

    private static let isoLock = NSLock()
    private nonisolated(unsafe) static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private nonisolated(unsafe) static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Parses the ISO-8601 timestamp Claude Code writes on each record.
    private static func claudeTimestamp(_ raw: Any?) -> Date? {
        guard let string = raw as? String else { return nil }
        isoLock.lock()
        defer { isoLock.unlock() }
        if let date = isoFractional.date(from: string) { return date }
        return isoBasic.date(from: string)
    }

    /// Extracts the first real user request from a transcript's leading records.
    ///
    /// This is the authoritative source for a session's opening line. Claude Code's
    /// `history.jsonl` is only a prompt log, and it is not always complete: for a long or resumed
    /// session it can begin mid-conversation, so its earliest entry is whatever the user typed
    /// last week ("卡住了？") rather than the request that started the work. The transcript always
    /// carries the real first turn.
    ///
    /// - Parameter headLines: Leading transcript records (whole lines, see `LeadingLineReader`).
    /// - Returns: A displayable title, or nil when the leading records hold no real request.
    public static func claudeTitleFromTranscript(headLines: [String]) -> String? {
        var firstUsable: String?
        for line in headLines {
            guard line.hasPrefix("{"),
                  let data = line.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String, type == "user",
                  let message = root["message"] as? [String: Any] else {
                continue
            }
            let raw: String
            if let text = message["content"] as? String {
                raw = text
            } else if let parts = message["content"] as? [[String: Any]] {
                guard let text = parts.first(where: { $0["type"] as? String == "text" })?["text"] as? String else {
                    continue
                }
                raw = text
            } else {
                continue
            }

            // A compacted transcript opens by replaying its history; the original request is
            // quoted inside that block, not before it. Its first "Human:" turn is usually the
            // injected CLAUDE.md preamble, so every human turn in the block is a candidate.
            let candidates = raw.hasPrefix("<conversation_history>")
                ? conversationHistoryTurns(raw)
                : [raw]

            for candidate in candidates {
                guard let title = cleanPromptTitle(candidate) else { continue }
                // An opener that says nothing about the work ("claude", "好的") should not name
                // the session; a later turn almost always states the actual task.
                if isSubstantiveOpening(title) { return title }
                if firstUsable == nil { firstUsable = title }
            }
        }
        return firstUsable
    }

    /// Every human turn inside a `<conversation_history>` replay block, in order.
    private static func conversationHistoryTurns(_ raw: String) -> [String] {
        var turns: [String] = []
        var searchStart = raw.startIndex
        while let humanRange = raw.range(of: "Human: ", range: searchStart..<raw.endIndex) {
            let rest = raw[humanRange.upperBound...]
            let end = rest.range(of: "\n\nAssistant:") ?? rest.range(of: "\n\nHuman: ")
            let turn = end.map { String(rest[rest.startIndex..<$0.lowerBound]) }
                ?? String(rest.prefix(2_000))
            turns.append(turn)
            guard let boundary = end else { break }
            searchStart = boundary.upperBound
        }
        return turns
    }

    /// Whether a cleaned opening line actually describes work, rather than being a stub prompt.
    ///
    /// A tool's own name ("claude", "codex") or a bare acknowledgement ("好的", "ok") carries no
    /// information about the task; the next turn almost always does.
    public static func isSubstantiveOpening(_ text: String) -> Bool {
        let stubs: Set<String> = [
            "claude", "codex", "cursor", "ok", "okay", "yes", "no", "hi", "hello",
            "好的", "好", "嗯", "继续", "是的", "可以", "行",
        ]
        if stubs.contains(text.lowercased()) { return false }
        if text.count >= 8 { return true }
        // Short but multi-word, or containing CJK, can still name a task ("看下分支", "fix it").
        let hasCJK = text.unicodeScalars.contains { $0.value >= 0x2E80 }
        let wordCount = text.split(whereSeparator: { $0.isWhitespace }).count
        return hasCJK && text.count >= 4 || wordCount >= 2
    }

    /// Picks the title that should represent a conversation built from several transcripts.
    ///
    /// Compaction splits one conversation across files, and each fragment's history starts at the
    /// point that fragment began — so the freshest fragment is often opened by a throwaway line
    /// ("好的"). The fragment whose opening prompt actually names the work is the useful one, so
    /// the longest candidate wins; a fragment with no usable title never displaces a real one.
    public static func preferredConversationTitle(_ candidates: [String?]) -> String? {
        candidates
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .max { $0.count < $1.count }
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
