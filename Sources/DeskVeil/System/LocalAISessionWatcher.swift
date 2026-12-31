import DeskVeilCore
import Foundation
import SQLite3

/// Lightweight, read-only local session watcher that automatically detects live AI coding activity
/// from Antigravity CLI, Claude Code, Codex, DeepSeek Harness and Alma without requiring agents to
/// manually call MCP tools.
/// Uses per-file (modDate, fileSize) caching and snapshot diffing to keep background disk I/O
/// and main-thread wakeups near zero when sessions are idle.
final class LocalAISessionWatcher: @unchecked Sendable {
    private struct CachedSessionFile {
        let modDate: Date
        let fileSize: Int
        let title: String?
        let tailLines: [String]
        /// Conversation identity (Claude Code only): survives compaction, unlike the file name.
        let conversationKey: String?
        /// Title taken from the transcript's own first user turn (Claude Code only). Authoritative
        /// over `history.jsonl`, which can begin mid-conversation for long or resumed sessions.
        let transcriptTitle: String?
        /// Trailing user turns (Claude Code only). Compaction can rewrite a transcript with fresh
        /// `uuid`s, and the live edge of the conversation is what both copies still share.
        let tailTurns: [SessionHeuristics.ClaudeTailTurn]
        /// Opening user turns (Claude Code only). When one copy runs ahead the endings diverge,
        /// but a compacted transcript still quotes the conversation from its start.
        let openingTurns: [String]
        /// Conversation identity from a Codex rollout's `session_meta` record.
        let codexMeta: SessionHeuristics.CodexSessionMeta?
    }

    private let homeDirectory: URL
    private let onSnapshot: @Sendable ([AITaskItem]) -> Void
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.deskveil.sessionwatcher", qos: .utility)

    // Accessed exclusively on `queue`
    private var fileCache: [String: CachedSessionFile] = [:]
    private var lastSnapshot: [AITaskItem]?
    /// Tools the owner switched off. Scanners skip these entirely, so no card from a disabled
    /// tool reaches the lock screen. Updated on `queue` from the main actor.
    private var disabledTools: Set<String> = []

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        onSnapshot: @escaping @Sendable ([AITaskItem]) -> Void
    ) {
        self.homeDirectory = homeDirectory
        self.onSnapshot = onSnapshot
    }

    /// Applies the owner's tracking choices. Called on the main actor; hops to the watcher queue
    /// so the scanners and this setter never race.
    func updateDisabledTools(_ rawValue: [String]) {
        queue.async { [weak self] in
            self?.disabledTools = Set(rawValue)
        }
    }

    func start() {
        stop()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.0, repeating: 3.0, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let items = self.scanActiveSessions()
            if items != self.lastSnapshot {
                self.lastSnapshot = items
                self.onSnapshot(items)
            }
        }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
    }

    private func scanActiveSessions() -> [AITaskItem] {
        let now = Date()
        let cutoff = now.addingTimeInterval(-30 * 60) // Active within last 30 minutes
        var seenPaths = Set<String>()
        var results: [AITaskItem] = []

        // Skip tools the owner switched off before touching their files at all.
        func enabled(_ tool: AIToolKind) -> Bool { !disabledTools.contains(tool.rawValue) }

        if enabled(.antigravity) {
            results.append(contentsOf: scanAntigravitySessions(since: cutoff, now: now, seenPaths: &seenPaths))
        }
        if enabled(.claudeCode) {
            results.append(contentsOf: scanClaudeCodeSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        }
        if enabled(.codex) {
            results.append(contentsOf: scanCodexSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        }
        if enabled(.dsh) {
            results.append(contentsOf: scanDSHSessions(since: cutoff, now: now))
        }
        if enabled(.alma) {
            results.append(contentsOf: scanAlmaThreads(since: cutoff, now: now))
        }

        // Evict stale cache entries so memory stays bounded
        if fileCache.count > seenPaths.count {
            fileCache = fileCache.filter { seenPaths.contains($0.key) }
        }
        // Cap AFTER merging every agent. Truncating inside each scanner let the busiest agent
        // (usually Claude) crowd the others off the lock screen entirely.
        let ranked = results.sorted { lhs, rhs in
            if lhs.state != rhs.state {
                return Self.watchPriority(lhs.state) < Self.watchPriority(rhs.state)
            }
            return lhs.updatedAt > rhs.updatedAt
        }
        // Duplicate cards for one conversation are collapsed by conversation identity inside each
        // scanner, not here: `claude --resume` forks and compaction replays both keep the original
        // conversation's first record, while two genuinely separate sessions that merely share a
        // title (Claude Code titles a lot of sessions "/model", "2", "cleanup") do not. Deduping on
        // (tool, title) — which this used to do — merged those unrelated sessions into one card.
        return Array(ranked.prefix(Self.maxWatchedItems))
    }

    /// How many sessions the lock screen keeps overall, across all agents.
    static let maxWatchedItems = 8

    static func watchPriority(_ state: AITaskState) -> Int {
        switch state {
        case .waitingApproval: return 0
        case .working: return 1
        case .error: return 2
        case .idle: return 3
        case .completed: return 4
        }
    }

    private func cachedData(
        for url: URL,
        modDate: Date,
        fileSize: Int,
        needsHeadTitle: Bool,
        needsTail: Bool,
        needsCodexMeta: Bool = false
    ) -> CachedSessionFile {
        let key = url.path
        if let existing = fileCache[key],
           existing.modDate == modDate,
           existing.fileSize == fileSize {
            return existing
        }
        // A Codex rollout's `session_meta` never changes, so it is parsed once per Codex file
        // (and skipped entirely for Claude Code transcripts).
        let codexMeta: SessionHeuristics.CodexSessionMeta?
        if needsCodexMeta {
            codexMeta = fileCache[key]?.codexMeta
                ?? SessionHeuristics.codexSessionMeta(
                    headLines: LeadingLineReader.leadingLines(url: url, maxBytes: 8_000)
                )
        } else {
            codexMeta = nil
        }
        // Preserve already-parsed head title across appends if file only grew
        let title: String?
        if needsHeadTitle {
            if let existing = fileCache[key], let cachedTitle = existing.title, fileSize >= existing.fileSize {
                title = cachedTitle
            } else {
                // Records are read whole, so a first line far larger than the budget (a compacted
                // Claude transcript replays its entire history into one record) still parses.
                title = extractFirstUserText(
                    from: LeadingLineReader.leadingLines(url: url, maxBytes: 8_000)
                )
            }
        } else {
            title = nil
        }

        let tailLines = needsTail ? readTailLines(url: url, maxBytes: 256_000) : []

        // The conversation key and the opening turn never change once the file exists, so parse
        // the leading records once and reuse both.
        let conversationKey: String?
        let transcriptTitle: String?
        let tailTurns: [SessionHeuristics.ClaudeTailTurn]
        var openingTurns: [String]
        if needsTail {
            // Reuse only a *substantive* cached title: a stub ("claude") is retried on the next
            // scan so the task that follows it can be picked up once it is written.
            if let existing = fileCache[key],
               let cachedKey = existing.conversationKey,
               let cachedTitle = existing.transcriptTitle,
               SessionHeuristics.isSubstantiveOpening(cachedTitle) {
                conversationKey = cachedKey
                transcriptTitle = cachedTitle
                openingTurns = existing.openingTurns
            } else {
                var headLines = LeadingLineReader.leadingLines(url: url, maxBytes: 64_000)
                conversationKey = SessionHeuristics.claudeConversationKey(headLines: headLines)
                // Claude Code's own summarised title is the best source when it exists.
                var found = SessionHeuristics.claudeAITitle(headLines: headLines)
                    ?? SessionHeuristics.claudeTitleFromTranscript(headLines: headLines)
                // A session can open with a stub ("claude") and only state its task later — often
                // past the first read. Look further before settling for the stub.
                if found.map(SessionHeuristics.isSubstantiveOpening) != true {
                    headLines = LeadingLineReader.leadingLines(url: url, maxBytes: 2_000_000)
                    found = SessionHeuristics.claudeAITitle(headLines: headLines)
                        ?? SessionHeuristics.claudeTitleFromTranscript(headLines: headLines)
                        ?? found
                }
                transcriptTitle = found
                // The opening is fixed once written, so it is parsed with the title and reused.
                openingTurns = SessionHeuristics.claudeOpeningTurns(headLines: headLines)
                // One turn is too little to recognise a conversation, and a transcript's first
                // records are often a single injected block. Read further before giving up.
                if openingTurns.count < 2 {
                    openingTurns = SessionHeuristics.claudeOpeningTurns(
                        headLines: LeadingLineReader.leadingLines(url: url, maxBytes: 2_000_000)
                    )
                }
            }
            // The live edge moves with every write, so it is recomputed from the fresh tail.
            tailTurns = SessionHeuristics.claudeTailTurns(tailLines: tailLines)
        } else {
            conversationKey = nil
            transcriptTitle = nil
            tailTurns = []
            openingTurns = []
        }

        let entry = CachedSessionFile(
            modDate: modDate,
            fileSize: fileSize,
            title: title,
            tailLines: tailLines,
            conversationKey: conversationKey,
            transcriptTitle: transcriptTitle,
            tailTurns: tailTurns,
            openingTurns: openingTurns,
            codexMeta: codexMeta
        )
        fileCache[key] = entry
        return entry
    }

    // MARK: - Antigravity CLI (~/.gemini/antigravity-cli)
    //
    // Antigravity keeps an authoritative SQLite summary of every conversation next to the
    // transcripts: `title`, `status` (`CASCADE_RUN_STATUS_*`), `not_fully_idle` and
    // `last_modified_time`. Reading it beats parsing transcripts, whose USER_INPUT payloads are
    // wrapped in megabytes of injected system instructions and whose JSON has no tool name field.

    typealias AntigravitySummary = SessionHeuristics.AntigravitySummary

    /// Reads Antigravity's conversation summaries. The DB is opened strictly read-only so
    /// DeskVeil never takes a write lock on a live Antigravity session.
    func antigravitySummaries() -> [AntigravitySummary] {
        let dbPath = homeDirectory
            .appendingPathComponent(".gemini/antigravity-cli/conversation_summaries.db").path
        guard FileManager.default.fileExists(atPath: dbPath) else { return [] }
        let dbModDate = Self.fileModDate(dbPath)
        if let cached = antigravityCache, cached.dbModDate == dbModDate {
            return cached.rows
        }

        var rows: [AntigravitySummary] = []
        var db: OpaquePointer?
        // Antigravity keeps this DB in WAL mode. Opening it read-only the normal way returns
        // SQLITE_CANTOPEN (the WAL/-shm handshake needs write access), so use `immutable=1`:
        // it tells SQLite the file cannot change underneath us and reads it without a lock.
        let uri = "file:\(dbPath)?immutable=1"
        if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK {
            defer { sqlite3_close(db) }
            sqlite3_busy_timeout(db, 250)
            let sql = """
                SELECT conversation_id, title, status, not_fully_idle, killed, last_modified_time
                FROM conversation_summaries
                WHERE nesting_depth = 0
                ORDER BY last_modified_time DESC
                LIMIT 40
                """
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
                defer { sqlite3_finalize(stmt) }
                let parser = ISO8601DateFormatter()
                parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
                while sqlite3_step(stmt) == SQLITE_ROW {
                    guard let idC = sqlite3_column_text(stmt, 0) else { continue }
                    let rawDate = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
                    guard let lastModified = SessionHeuristics.parseSQLiteDate(rawDate, parser: parser) else {
                        continue
                    }
                    rows.append(AntigravitySummary(
                        id: String(cString: idC),
                        title: sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? "",
                        status: sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? "",
                        notFullyIdle: sqlite3_column_int(stmt, 3) != 0,
                        killed: sqlite3_column_int(stmt, 4) != 0,
                        lastModified: lastModified
                    ))
                }
            }
        }
        antigravityCache = (dbModDate, rows)
        return rows
    }

    private var antigravityCache: (dbModDate: Date?, rows: [AntigravitySummary])?

    static func fileModDate(_ path: String) -> Date? {
        try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }

    private func scanAntigravitySessions(since cutoff: Date, now: Date, seenPaths: inout Set<String>) -> [AITaskItem] {
        var items: [AITaskItem] = []
        for summary in antigravitySummaries() {
            let active = summary.status != "CASCADE_RUN_STATUS_IDLE" || summary.notFullyIdle
            guard active || summary.lastModified >= cutoff else { continue }
            let (state, detail) = SessionHeuristics.antigravityState(for: summary, now: now)
            // The stored title is sometimes a raw planner blob for tool-only sessions; fall back
            // to a stable short label instead of showing JSON on the lock screen.
            let title = SessionHeuristics.cleanSessionTitle(summary.title)
                ?? "Antigravity 会话 \(summary.id.prefix(6))"
            seenPaths.insert(summary.id)
            items.append(AITaskItem(
                id: "agy-\(summary.id)",
                tool: .antigravity,
                title: title,
                detail: detail,
                state: state,
                updatedAt: summary.lastModified,
                source: .watch
            ))
        }
        return items
    }

    // MARK: - Claude Code (~/.claude/projects/*/*.jsonl)

    private func scanClaudeCodeSessions(since cutoff: Date, now: Date, seenPaths: inout Set<String>) -> [AITaskItem] {
        let projectsDir = homeDirectory.appendingPathComponent(".claude/projects")
        guard let projectDirs = try? FileManager.default.contentsOfDirectory(
            at: projectsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [AITaskItem] = []
        let historyTitles = claudeHistoryTitles()
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        // Compacted sessions replay the same conversation into a new file with a new sessionId but
        // an identical `uuid` chain, so the same work would be listed twice. Track which
        // conversations are already on the list and keep only the freshest transcript — while
        // remembering every fragment's title, because the freshest fragment is usually the one
        // opened by a throwaway line ("好的") rather than by the request that names the work.
        var itemsByConversation: [String: Int] = [:]
        var titlesByConversation: [String: [String?]] = [:]
        var claudeTails: [Int: (turns: [SessionHeuristics.ClaudeTailTurn], opening: [String])] = [:]
        for projDir in projectDirs {
            // Tool-driven runs (a helper spawning `claude -p` in a temp directory) are not work
            // the owner started, so they must never reach the lock screen. Claude Code names their
            // project folder after the temp path, which is the only trace visible from here.
            guard !SessionHeuristics.isToolSpawnedClaudeProject(projDir.lastPathComponent) else { continue }
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: projDir,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else { continue }

            for file in files where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(forKeys: resourceKeys),
                      let modDate = values.contentModificationDate,
                      modDate >= cutoff else {
                    continue
                }
                seenPaths.insert(file.path)

                let data = cachedData(
                    for: file,
                    modDate: modDate,
                    fileSize: values.fileSize ?? 0,
                    needsHeadTitle: false,
                    needsTail: true
                )
                let projectName = projDir.lastPathComponent
                    .split(separator: "-")
                    .last
                    .map(String.init) ?? projDir.lastPathComponent
                let (state, detail) = inferClaudeState(tailLines: data.tailLines, modifiedAt: modDate, now: now)

                let sessionID = file.deletingPathExtension().lastPathComponent
                // The transcript's own first turn wins: `history.jsonl` is a prompt log and can
                // start mid-conversation, which named sessions after whatever was typed last.
                let sessionTitle = data.transcriptTitle ?? historyTitles[sessionID]
                var item = AITaskItem(
                    // Native session id: this is the same id Claude Code hooks report, so hook
                    // updates and passive scans land on one card instead of two.
                    id: sessionID,
                    tool: .claudeCode,
                    title: sessionTitle ?? projectName,
                    detail: detail,
                    state: state,
                    updatedAt: modDate,
                    source: .watch,
                    userActivityAt: SessionHeuristics.claudeLastUserTurnAt(tailLines: data.tailLines)
                )

                // Identity of the conversation, in order of reliability: the shared `uuid` chain,
                // then the conversation's own words. Compaction can regenerate every `uuid`, and
                // then only the words still tie the fragments together.
                // The same identity is the dismissal key, so clearing a merged card sticks even
                // though the surviving transcript — and therefore `id` — keeps changing.
                let tailMatchIndex = claudeTails.first {
                    let sameTail = SessionHeuristics.claudeTailsBelongTogether($0.value.turns, data.tailTurns)
                    // Once one copy runs ahead the endings diverge, but a compacted transcript
                    // still quotes the conversation's opening, which ties them together.
                    return sameTail
                        || SessionHeuristics.claudeOpeningsBelongTogether($0.value.opening, data.openingTurns)
                }?.key
                var identity = data.conversationKey
                if let tailMatchIndex {
                    identity = itemsByConversation.first { $0.value == tailMatchIndex }?.key
                        ?? "tail:\(tailMatchIndex)"
                    if itemsByConversation[identity!] == nil {
                        itemsByConversation[identity!] = tailMatchIndex
                        titlesByConversation[identity!] = [items[tailMatchIndex].title]
                    }
                }
                if let identity {
                    // Only a title that actually came from a transcript or history counts as a
                    // candidate; the project-name fallback is shared by every fragment.
                    let titleCandidate = sessionTitle
                    if let existingIndex = itemsByConversation[identity] {
                        // Same conversation seen before: keep whichever transcript is newer, but
                        // let the fragment that names the work supply the title.
                        titlesByConversation[identity]?.append(titleCandidate)
                        let existing = items[existingIndex]
                        var merged = item.updatedAt > existing.updatedAt ? item : existing
                        // The freshest user turn across all fragments is when the user most
                        // recently spoke; a compaction replay keeps rewriting files without new
                        // input and must not look like the user resumed the conversation.
                        merged.userActivityAt = max(item.activityAt, existing.activityAt)
                        merged.title = SessionHeuristics.preferredConversationTitle(
                            titlesByConversation[identity] ?? []
                        ) ?? merged.title
                        merged.dismissKey = identity
                        items[existingIndex] = merged
                        continue
                    }
                    itemsByConversation[identity] = items.count
                    titlesByConversation[identity] = [titleCandidate]
                    item.dismissKey = identity
                }
                if !data.tailTurns.isEmpty || !data.openingTurns.isEmpty {
                    claudeTails[items.count] = (data.tailTurns, data.openingTurns)
                }
                items.append(item)
            }
        }
        return items
    }

    // MARK: - Claude Code prompt history (~/.claude/history.jsonl)

    private var claudeHistoryCache: (modDate: Date, titles: [String: String])?

    /// Earliest clean user prompt per sessionId, read from Claude Code's prompt history — the same
    /// text `claude --resume` lists for a session. Cached by file mtime.
    ///
    /// The whole file is scanned, not a trailing window. A long-running session keeps appending to
    /// the history, so its opening prompt slides further and further from the end; a fixed tail
    /// window silently renamed such sessions after whatever they were asked most recently.
    private func claudeHistoryTitles() -> [String: String] {
        let url = homeDirectory.appendingPathComponent(".claude/history.jsonl")
        guard let modDate = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate else {
            return [:]
        }
        if let cached = claudeHistoryCache, cached.modDate == modDate {
            return cached.titles
        }
        var titles: [String: String] = [:]
        Self.forEachLine(url: url) { line in
            guard line.contains("\"display\":\""), line.contains("\"sessionId\":\""),
                  let dict = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let sessionID = dict["sessionId"] as? String,
                  let display = dict["display"] as? String,
                  titles[sessionID] == nil,
                  let cleaned = Self.cleanPromptTitle(display) else {
                return
            }
            // File order is chronological, so the first clean prompt wins = the session's opener.
            titles[sessionID] = cleaned
        }
        claudeHistoryCache = (modDate, titles)
        return titles
    }

    /// Streams a file line by line, keeping memory flat regardless of how large the log grows.
    private static func forEachLine(url: URL, _ body: (String) -> Void) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var pending = Data()
        while let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            pending.append(chunk)
            var cursor = pending.startIndex
            while let newline = pending[cursor...].firstIndex(of: 0x0A) {
                body(String(decoding: pending[cursor..<newline], as: UTF8.self))
                cursor = pending.index(after: newline)
            }
            if cursor > pending.startIndex {
                pending = cursor < pending.endIndex ? Data(pending[cursor...]) : Data()
            }
        }
        if !pending.isEmpty {
            body(String(decoding: pending, as: UTF8.self))
        }
    }

    /// Drops slash-command output, compaction/summary prompts and other injected text.
    /// Lives in DeskVeilCore so the rules are unit-tested against real history strings.
    static func cleanPromptTitle(_ raw: String) -> String? {
        SessionHeuristics.cleanPromptTitle(raw)
    }

    private func inferClaudeState(tailLines: [String], modifiedAt: Date, now: Date) -> (AITaskState, String) {
        let age = now.timeIntervalSince(modifiedAt)
        let turn = SessionHeuristics.claudeTurnState(tailLines: tailLines)
        return SessionHeuristics.claudeState(turn: turn, age: age)
    }

    // MARK: - Codex thread names (~/.codex/session_index.jsonl)

    private var codexIndexCache: (modDate: Date, names: [String: String])?

    /// Official thread names keyed by session id (written when a thread is renamed/indexed).
    /// Cached by file mtime.
    private func codexThreadNames() -> [String: String] {
        let url = homeDirectory.appendingPathComponent(".codex/session_index.jsonl")
        guard let modDate = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate else {
            return [:]
        }
        if let cached = codexIndexCache, cached.modDate == modDate {
            return cached.names
        }
        var names: [String: String] = [:]
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                guard let dict = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let id = dict["id"] as? String,
                      let name = dict["thread_name"] as? String, !name.isEmpty else {
                    continue
                }
                names[id] = name
            }
        }
        codexIndexCache = (modDate, names)
        return names
    }

    /// `rollout-2026-11-25T11-37-49-<uuid>.jsonl` → `<uuid>` (last 36 chars, shape-checked).
    static func codexSessionID(fromFileName name: String) -> String? {
        guard name.hasSuffix(".jsonl"), name.count >= 37 else { return nil }
        let id = String(name.dropLast(6).suffix(36))
        let parts = id.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.map(\.count) == [8, 4, 4, 4, 12],
              id.allSatisfy({ $0.isHexDigit || $0 == "-" }) else {
            return nil
        }
        return id
    }

    // MARK: - Codex (~/.codex/sessions/YYYY/MM/DD/*.jsonl)

    private func scanCodexSessions(since cutoff: Date, now: Date, seenPaths: inout Set<String>) -> [AITaskItem] {
        let sessionsDir = homeDirectory.appendingPathComponent(".codex/sessions")
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]

        // Only walk YYYY/MM/DD folders touched inside the window instead of recursively
        // enumerating every historical session on each 3-second tick.
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone.current
        var day = calendar.startOfDay(for: cutoff)
        var dateDirs: [URL] = []
        while day <= now {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            dateDirs.append(sessionsDir
                .appendingPathComponent(String(format: "%04d", c.year ?? 0))
                .appendingPathComponent(String(format: "%02d", c.month ?? 0))
                .appendingPathComponent(String(format: "%02d", c.day ?? 0)))
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }

        var items: [AITaskItem] = []
        let threadNames = codexThreadNames()
        // Codex writes a fresh rollout file every time a thread is resumed, all sharing one
        // conversation. Keep the newest rollout per conversation so one thread is one card.
        var itemsByConversation: [String: Int] = [:]
        for dateDir in dateDirs {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dateDir,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let values = try? file.resourceValues(forKeys: resourceKeys),
                      let modDate = values.contentModificationDate,
                      modDate >= cutoff else {
                    continue
                }
                seenPaths.insert(file.path)

                let data = cachedData(
                    for: file,
                    modDate: modDate,
                    fileSize: values.fileSize ?? 0,
                    needsHeadTitle: true,
                    needsTail: true,
                    needsCodexMeta: true
                )
                let age = now.timeIntervalSince(modDate)
                let sessionID = Self.codexSessionID(fromFileName: file.lastPathComponent)
                let title = sessionID.flatMap { threadNames[$0] } ?? data.title ?? "Codex 会话"
                let (state, detail) = SessionHeuristics.inferCodexState(tailLines: data.tailLines, age: age)

                // The conversation key collapses resumed rollouts; without a meta record fall back
                // to the rollout's own id so unrelated files never merge.
                let conversationKey = data.codexMeta?.conversationKey ?? sessionID
                let item = AITaskItem(
                    // Native thread id: Codex hooks report the same id, so both paths merge.
                    id: sessionID ?? "watch-codex-\(file.deletingPathExtension().lastPathComponent)",
                    tool: .codex,
                    title: title,
                    detail: detail,
                    state: state,
                    updatedAt: modDate,
                    source: .watch,
                    dismissKey: conversationKey
                )
                if let conversationKey {
                    if let existingIndex = itemsByConversation[conversationKey] {
                        // Keep whichever rollout is newer; a resumed thread's newest file is the
                        // live one, and its title comes from the shared thread name anyway.
                        if items[existingIndex].updatedAt < item.updatedAt {
                            items[existingIndex] = item
                        }
                        continue
                    }
                    itemsByConversation[conversationKey] = items.count
                }
                items.append(item)
            }
        }
        return items
    }

    // MARK: - DeepSeek Harness (~/.dsh/sessions/*/<session>/session.v4.jsonl.zstd)
    //
    // Discovery is mtime-only on the session log (zero-dependency). Title and turn state
    // come from DSH's plain-JSON projection cache (see dshSessionInfo); if that is missing
    // we fall back to the workspace directory name and a recent-activity heuristic.

    private func scanDSHSessions(since cutoff: Date, now: Date) -> [AITaskItem] {
        let root = homeDirectory.appendingPathComponent(".dsh/sessions")
        // DSH is optional (and was retired on this machine in favour of Alma): skip the whole
        // directory walk instead of enumerating a path that will never exist.
        guard FileManager.default.fileExists(atPath: root.path) else { return [] }
        guard let workspaces = try? FileManager.default.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [AITaskItem] = []
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        for wsDir in workspaces {
            guard let sessionDirs = try? FileManager.default.contentsOfDirectory(
                at: wsDir,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for sessionDir in sessionDirs {
                let logURL = sessionDir.appendingPathComponent("session.v4.jsonl.zstd")
                guard let values = try? logURL.resourceValues(forKeys: resourceKeys),
                      let modDate = values.contentModificationDate,
                      modDate >= cutoff else {
                    continue
                }
                let age = now.timeIntervalSince(modDate)
                let sessionID = sessionDir.lastPathComponent
                let info = dshSessionInfo(sessionID: sessionID)
                let fallbackTitle = wsDir.lastPathComponent
                    .split(separator: "-")
                    .last
                    .map(String.init) ?? "DSH"
                // Prefer DSH's own turn state, but guard against crashed sessions stuck open.
                let turnOpen = info?.turnOpen ?? (age < 120)
                let working = turnOpen && age < SessionHeuristics.antigravityStaleRunWindow
                let cleanTitle = info?.title.flatMap { SessionHeuristics.cleanSessionTitle($0) } ?? fallbackTitle
                let detail = working ? "正在执行任务" : (turnOpen ? "已完成 · 长时间无更新" : "已完成")
                items.append(AITaskItem(
                    id: sessionID,
                    tool: .dsh,
                    title: cleanTitle,
                    detail: detail,
                    state: working ? .working : .completed,
                    updatedAt: modDate,
                    source: .watch
                ))
            }
        }
        return items
    }

    // MARK: - DeepSeek Harness projection cache (~/.dsh/storages/session_projcache)

    private struct DSHSessionInfo {
        let modDate: Date
        let title: String?
        let turnOpen: Bool?
    }

    // Accessed exclusively on `queue`
    private var dshInfoCache: [String: DSHSessionInfo] = [:]

    /// Reads DSH's plain-JSON projection cache for one session: the official title
    /// (`rows.title.val`, LLM-generated, same as the DSH session list) and whether a
    /// turn is currently open (`rows.turnBoundary.val.lastStepBoundary.kind == "start"`).
    /// Cached by file mtime so repeated 3s scans never re-parse an unchanged file.
    private func dshSessionInfo(sessionID: String) -> DSHSessionInfo? {
        let url = homeDirectory
            .appendingPathComponent(".dsh/storages/session_projcache/sessions")
            .appendingPathComponent("\(sessionID).json")
        guard let modDate = try? url.resourceValues(forKeys: [.contentModificationDateKey])
            .contentModificationDate else {
            return nil
        }
        if let cached = dshInfoCache[sessionID], cached.modDate == modDate {
            return cached
        }
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = (root["record"] as? [String: Any])?["rows"] as? [String: Any] else {
            return nil
        }
        let title = (rows["title"] as? [String: Any])?["val"] as? String
        var turnOpen: Bool?
        if let boundary = (rows["turnBoundary"] as? [String: Any])?["val"] as? [String: Any],
           let step = boundary["lastStepBoundary"] as? [String: Any],
           let kind = step["kind"] as? String {
            turnOpen = (kind == "start")
        }
        let info = DSHSessionInfo(modDate: modDate, title: title, turnOpen: turnOpen)
        if dshInfoCache.count > 300 {
            dshInfoCache.removeAll(keepingCapacity: true)
        }
        dshInfoCache[sessionID] = info
        return info
    }

    // MARK: - Alma (local server http://localhost:23001)

    private final class AlmaResponseBox: @unchecked Sendable {
        var data: Data?
    }

    // Accessed exclusively on `queue`
    private var almaBackoffUntil: Date?
    private var almaFailureCount: Int = 0
    private lazy var almaFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private lazy var almaBasicFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// Alma's `/api/threads` carries an authoritative `isGenerating` flag along with the thread
    /// title, so no transcript guessing is involved and no approval state is ever inferred.
    private func scanAlmaThreads(since cutoff: Date, now: Date) -> [AITaskItem] {
        if let backoffUntil = almaBackoffUntil, now < backoffUntil {
            return []
        }
        let base = (ProcessInfo.processInfo.environment["ALMA_API_URL"] ?? "http://127.0.0.1:23001")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base)/api/threads?limit=20") else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 0.8)
        request.httpMethod = "GET"
        let box = AlmaResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            box.data = data
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + 1.0) == .success, let data = box.data else {
            almaFailureCount = min(almaFailureCount + 1, 4)
            let delay = min(60.0, 10.0 * pow(2.0, Double(almaFailureCount - 1)))
            almaBackoffUntil = now.addingTimeInterval(delay)
            return []
        }
        almaFailureCount = 0
        almaBackoffUntil = nil
        guard let threads = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }

        var items: [AITaskItem] = []
        for thread in threads {
            guard let id = thread["id"] as? String, !id.isEmpty else { continue }
            let generating = (thread["isGenerating"] as? Bool) ?? false
            let updatedAt = almaDate(thread["updatedAt"] as? String) ?? now
            guard generating || updatedAt >= cutoff else { continue }
            let rawTitle = (thread["title"] as? String) ?? ""
            let title = SessionHeuristics.cleanSessionTitle(rawTitle) ?? "Alma 会话 \(id.prefix(6))"
            let (state, detail) = SessionHeuristics.almaState(
                isGenerating: generating, updatedAt: updatedAt, now: now
            )
            items.append(AITaskItem(
                id: "alma-\(id)",
                tool: .alma,
                title: title,
                detail: detail,
                state: state,
                updatedAt: updatedAt,
                source: .watch
            ))
        }
        return items
    }

    private func almaDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        if let date = almaFractionalFormatter.date(from: raw) { return date }
        return almaBasicFormatter.date(from: raw)
    }

    // MARK: - File Helpers

    private func readTailLines(url: URL, maxBytes: Int) -> [String] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        let fileSize = fh.seekToEndOfFile()
        let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        fh.seek(toFileOffset: offset)
        let data = fh.readDataToEndOfFile()
        // Seeking into the middle of a UTF-8 sequence yields bytes that cannot be decoded, and
        // `String(data:encoding:)` then fails for the WHOLE buffer — turning the tail into an
        // empty string and silently disabling every judgement made from it. Decode leniently,
        // then drop the partial first line.
        var text = String(decoding: data, as: UTF8.self)
        if offset > 0, let firstNewline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: firstNewline)...])
        }
        return text.components(separatedBy: "\n")
    }

    private func extractFirstUserText(from lines: [String]) -> String? {
        if let parsed = SessionHeuristics.codexFirstUserPrompt(headLines: lines) {
            return parsed
        }
        for line in lines {
            guard let text = Self.extractQuotedValue(after: "\"text\":\"", in: line)
                ?? Self.extractQuotedValue(after: "\"content\":\"", in: line) else { continue }
            let cleaned = text
                .replacingOccurrences(of: "\\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let title = Self.cleanSessionTitle(cleaned) { return title }
        }
        return nil
    }

    /// Delegates to DeskVeilCore so title length and noise filtering stay uniform across agents.
    static func cleanSessionTitle(_ raw: String) -> String? {
        SessionHeuristics.cleanSessionTitle(raw)
    }

    static func extractQuotedValue(after marker: String, in line: String) -> String? {
        guard let start = line.range(of: marker)?.upperBound else { return nil }
        guard let end = line[start...].firstIndex(of: "\"") else { return nil }
        return String(line[start..<end])
    }

    deinit {
        stop()
    }
}
