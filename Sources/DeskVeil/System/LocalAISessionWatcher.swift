import DeskVeilCore
import Foundation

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
    }

    private let homeDirectory: URL
    private let onSnapshot: @Sendable ([AITaskItem]) -> Void
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.deskveil.sessionwatcher", qos: .utility)

    // Accessed exclusively on `queue`
    private var fileCache: [String: CachedSessionFile] = [:]
    private var lastSnapshot: [AITaskItem]?

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        onSnapshot: @escaping @Sendable ([AITaskItem]) -> Void
    ) {
        self.homeDirectory = homeDirectory
        self.onSnapshot = onSnapshot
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

        results.append(contentsOf: scanAntigravitySessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanClaudeCodeSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanCodexSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanDSHSessions(since: cutoff, now: now))
        results.append(contentsOf: scanAlmaThreads(since: cutoff, now: now))

        // Evict stale cache entries so memory stays bounded
        if fileCache.count > seenPaths.count {
            fileCache = fileCache.filter { seenPaths.contains($0.key) }
        }
        return results
    }

    private func cachedData(
        for url: URL,
        modDate: Date,
        fileSize: Int,
        needsHeadTitle: Bool,
        needsTail: Bool
    ) -> CachedSessionFile {
        let key = url.path
        if let existing = fileCache[key],
           existing.modDate == modDate,
           existing.fileSize == fileSize {
            return existing
        }
        // Preserve already-parsed head title across appends if file only grew
        let title: String?
        if needsHeadTitle {
            if let existing = fileCache[key], let cachedTitle = existing.title, fileSize >= existing.fileSize {
                title = cachedTitle
            } else {
                title = extractFirstUserText(from: readHeadLines(url: url, maxBytes: 8_000))
            }
        } else {
            title = nil
        }

        let tailLines = needsTail ? readTailLines(url: url, maxBytes: 24_000) : []
        let entry = CachedSessionFile(
            modDate: modDate,
            fileSize: fileSize,
            title: title,
            tailLines: tailLines
        )
        fileCache[key] = entry
        return entry
    }

    // MARK: - Antigravity CLI (~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl)

    private func scanAntigravitySessions(since cutoff: Date, now: Date, seenPaths: inout Set<String>) -> [AITaskItem] {
        let brainDir = homeDirectory.appendingPathComponent(".gemini/antigravity-cli/brain")
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: brainDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [AITaskItem] = []
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        for convDir in entries {
            let logURL = convDir.appendingPathComponent(".system_generated/logs/transcript.jsonl")
            guard let values = try? logURL.resourceValues(forKeys: resourceKeys),
                  let modDate = values.contentModificationDate,
                  modDate >= cutoff else {
                continue
            }
            seenPaths.insert(logURL.path)

            let data = cachedData(
                for: logURL,
                modDate: modDate,
                fileSize: values.fileSize ?? 0,
                needsHeadTitle: true,
                needsTail: true
            )
            let title = data.title ?? "Antigravity 会话 \(convDir.lastPathComponent.prefix(6))"
            let (state, detail) = inferAntigravityState(tailLines: data.tailLines, modifiedAt: modDate, now: now)

            items.append(AITaskItem(
                id: "agy-\(convDir.lastPathComponent)",
                tool: .antigravity,
                title: title,
                detail: detail,
                state: state,
                updatedAt: modDate,
                source: .watch
            ))
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
    }

    private func inferAntigravityState(tailLines: [String], modifiedAt: Date, now: Date) -> (AITaskState, String) {
        let age = now.timeIntervalSince(modifiedAt)
        // Only explicit hook / MCP reports mark a card as waiting for the user. Transcript
        // hints such as approval prompts are never guessed at from log text alone.
        for line in tailLines.reversed() {
            if let tool = extractQuotedValue(after: "\"name\":\"", in: line) ?? extractQuotedValue(after: "\"tool\":\"", in: line) {
                if age < 25 {
                    return (.working, "正在执行 · \(tool)")
                }
            }
        }
        if age < 15 {
            return (.working, "正在处理中...")
        }
        return (.completed, "已完成")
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
        for projDir in projectDirs {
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
                items.append(AITaskItem(
                    // Native session id: this is the same id Claude Code hooks report, so hook
                    // updates and passive scans land on one card instead of two.
                    id: sessionID,
                    tool: .claudeCode,
                    title: historyTitles[sessionID] ?? projectName,
                    detail: detail,
                    state: state,
                    updatedAt: modDate,
                    source: .watch
                ))
            }
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
    }

    // MARK: - Claude Code prompt history (~/.claude/history.jsonl)

    private var claudeHistoryCache: (modDate: Date, titles: [String: String])?

    /// Earliest clean user prompt per sessionId, read from the tail of Claude Code's prompt
    /// history — the same text `claude --resume` lists for a session. Cached by file mtime.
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
        if let data = try? Data(contentsOf: url, options: [.mappedIfSafe]) {
            let tail = data.count > 1_048_576 ? data.subdata(in: data.count - 1_048_576..<data.count) : data
            for line in String(decoding: tail, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: true) {
                guard line.contains("\"display\":\""), line.contains("\"sessionId\":\""),
                      let dict = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      let sessionID = dict["sessionId"] as? String,
                      let display = dict["display"] as? String,
                      titles[sessionID] == nil,
                      let cleaned = Self.cleanPromptTitle(display) else {
                    continue
                }
                titles[sessionID] = cleaned
            }
        }
        claudeHistoryCache = (modDate, titles)
        return titles
    }

    /// Drops slash-command output, compaction/summary prompts and other injected text.
    static func cleanPromptTitle(_ raw: String) -> String? {
        let noisePrefixes = [
            "<", "[Image", "The user stepped away", "The user changed the approval policy",
            "Time sampled", "Your task is to create a", "This session is being continued",
            "Caveat: The messages below", "[Request interrupted", "The following information",
        ]
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !noisePrefixes.contains(where: { text.hasPrefix($0) }) else { return nil }
        text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        if text.count > 42 { text = String(text.prefix(40)) + "…" }
        return text
    }

    private func inferClaudeState(tailLines: [String], modifiedAt: Date, now: Date) -> (AITaskState, String) {
        let age = now.timeIntervalSince(modifiedAt)
        // Find the newest tool call and check whether its result has been written yet. A call
        // without a result is simply still in flight: a long command, a slow network or a blocked
        // call — none of those is proof of an approval prompt. Only an explicit hook/MCP `waiting`
        // report is allowed to set the waiting state.
        var lastToolUse: (id: String, name: String, lineIndex: Int)?
        for (idx, line) in tailLines.enumerated() {
            guard let marker = line.range(of: "\"type\":\"tool_use\"") else { continue }
            let body = String(line[marker.upperBound...])
            guard let id = extractQuotedValue(after: "\"id\":\"", in: body),
                  id.hasPrefix("toolu_") else { continue }
            let name = extractQuotedValue(after: "\"name\":\"", in: body) ?? "工具"
            lastToolUse = (id, name, idx)
        }
        if let tool = lastToolUse {
            let hasResult = tailLines[tool.lineIndex...].contains { line in
                line.contains("\"tool_use_id\":\"\(tool.id)\"")
            }
            if !hasResult {
                return age < 45
                    ? (.working, "正在执行 · \(tool.name)")
                    : (.working, "正在执行 · \(tool.name) · \(Int(age)) 秒")
            }
        }
        for line in tailLines.reversed() where line.contains("\"stop_reason\":\"end_turn\"") {
            return (.completed, "已完成")
        }
        return age < 15 ? (.working, "正在推理中...") : (.completed, "已完成")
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
                    needsTail: false
                )
                let age = now.timeIntervalSince(modDate)
                let sessionID = Self.codexSessionID(fromFileName: file.lastPathComponent)
                let title = sessionID.flatMap { threadNames[$0] } ?? data.title ?? "Codex 会话"
                let state: AITaskState = age < 20 ? .working : .completed
                let detail = age < 20 ? "正在执行代码任务" : "已完成"

                items.append(AITaskItem(
                    // Native thread id: Codex hooks report the same id, so both paths merge.
                    id: sessionID ?? "watch-codex-\(file.deletingPathExtension().lastPathComponent)",
                    tool: .codex,
                    title: title,
                    detail: detail,
                    state: state,
                    updatedAt: modDate,
                    source: .watch
                ))
            }
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(2))
    }

    // MARK: - DeepSeek Harness (~/.dsh/sessions/*/<session>/session.v4.jsonl.zstd)
    //
    // Discovery is mtime-only on the session log (zero-dependency). Title and turn state
    // come from DSH's plain-JSON projection cache (see dshSessionInfo); if that is missing
    // we fall back to the workspace directory name and a recent-activity heuristic.

    private func scanDSHSessions(since cutoff: Date, now: Date) -> [AITaskItem] {
        let root = homeDirectory.appendingPathComponent(".dsh/sessions")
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
                // Prefer DSH's own turn state; fall back to recent-activity heuristic.
                let working = info?.turnOpen ?? (age < 120)
                items.append(AITaskItem(
                    id: sessionID,
                    tool: .dsh,
                    title: info?.title ?? fallbackTitle,
                    detail: working ? "正在执行任务" : "已完成",
                    state: working ? .working : .completed,
                    updatedAt: modDate,
                    source: .watch
                ))
            }
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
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

    /// Alma's `/api/threads` carries an authoritative `isGenerating` flag along with the thread
    /// title, so no transcript guessing is involved and no approval state is ever inferred.
    private func scanAlmaThreads(since cutoff: Date, now: Date) -> [AITaskItem] {
        let base = (ProcessInfo.processInfo.environment["ALMA_API_URL"] ?? "http://127.0.0.1:23001")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base)/api/threads?limit=20") else { return [] }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 1.5)
        request.httpMethod = "GET"
        let box = AlmaResponseBox()
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: request) { data, _, _ in
            box.data = data
            semaphore.signal()
        }.resume()
        guard semaphore.wait(timeout: .now() + 2.0) == .success, let data = box.data else { return [] }
        guard let threads = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }

        var items: [AITaskItem] = []
        for thread in threads {
            guard let id = thread["id"] as? String, !id.isEmpty else { continue }
            let generating = (thread["isGenerating"] as? Bool) ?? false
            let updatedAt = almaDate(thread["updatedAt"] as? String) ?? now
            guard generating || updatedAt >= cutoff else { continue }
            let rawTitle = (thread["title"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = rawTitle.isEmpty ? "Alma 会话 \(id.prefix(6))" : rawTitle
            items.append(AITaskItem(
                id: "alma-\(id)",
                tool: .alma,
                title: String(title.prefix(60)),
                detail: generating ? "正在生成回复" : "已完成",
                state: generating ? .working : .completed,
                updatedAt: updatedAt,
                source: .watch
            ))
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
    }

    private func almaDate(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }

    // MARK: - File Helpers

    private func readHeadLines(url: URL, maxBytes: Int) -> [String] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        let data = fh.readData(ofLength: maxBytes)
        return (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\n")
    }

    private func readTailLines(url: URL, maxBytes: Int) -> [String] {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? fh.close() }
        let fileSize = fh.seekToEndOfFile()
        let offset = fileSize > UInt64(maxBytes) ? fileSize - UInt64(maxBytes) : 0
        fh.seek(toFileOffset: offset)
        let data = fh.readDataToEndOfFile()
        return (String(data: data, encoding: .utf8) ?? "").components(separatedBy: "\n")
    }

    private func extractFirstUserText(from lines: [String]) -> String? {
        for line in lines {
            if let text = extractQuotedValue(after: "\"text\":\"", in: line)
                ?? extractQuotedValue(after: "\"content\":\"", in: line) {
                let cleaned = text
                    .replacingOccurrences(of: "\\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if cleaned.count >= 2 && !cleaned.hasPrefix("{") {
                    return cleaned.count > 24 ? String(cleaned.prefix(24)) + "…" : cleaned
                }
            }
        }
        return nil
    }

    private func extractQuotedValue(after marker: String, in line: String) -> String? {
        guard let start = line.range(of: marker)?.upperBound else { return nil }
        guard let end = line[start...].firstIndex(of: "\"") else { return nil }
        return String(line[start..<end])
    }

    deinit {
        stop()
    }
}
