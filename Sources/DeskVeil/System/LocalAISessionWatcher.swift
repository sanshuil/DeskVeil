import DeskVeilCore
import Foundation

/// Lightweight, read-only local session watcher that automatically detects live AI coding activity
/// from Antigravity CLI, Claude Code, Codex, and DeepSeek Harness without requiring agents to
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
        let cutoff = now.addingTimeInterval(-15 * 60) // Active within last 15 minutes
        var seenPaths = Set<String>()
        var results: [AITaskItem] = []

        results.append(contentsOf: scanAntigravitySessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanClaudeCodeSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanCodexSessions(since: cutoff, now: now, seenPaths: &seenPaths))
        results.append(contentsOf: scanDSHSessions(since: cutoff, now: now))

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
                id: "watch-agy-\(convDir.lastPathComponent)",
                tool: .antigravity,
                title: title,
                detail: detail,
                state: state,
                updatedAt: modDate
            ))
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
    }

    private func inferAntigravityState(tailLines: [String], modifiedAt: Date, now: Date) -> (AITaskState, String) {
        let age = now.timeIntervalSince(modifiedAt)
        for line in tailLines.reversed() {
            if line.contains("ask_question") || line.contains("request_approval") || line.contains("BypassSandbox") {
                if age < 180 {
                    return (.waitingApproval, "等待确认 · 交互审批")
                }
            }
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

                items.append(AITaskItem(
                    id: "watch-cc-\(file.deletingPathExtension().lastPathComponent)",
                    tool: .claudeCode,
                    title: projectName,
                    detail: detail,
                    state: state,
                    updatedAt: modDate
                ))
            }
        }
        return Array(items.sorted { $0.updatedAt > $1.updatedAt }.prefix(3))
    }

    private func inferClaudeState(tailLines: [String], modifiedAt: Date, now: Date) -> (AITaskState, String) {
        let age = now.timeIntervalSince(modifiedAt)
        for line in tailLines.reversed() {
            if line.contains("\"type\":\"tool_use\"") {
                let toolName = extractQuotedValue(after: "\"name\":\"", in: line) ?? "工具"
                if age >= 8 && age < 300 && (toolName == "Bash" || toolName == "Write" || toolName == "Edit") {
                    return (.waitingApproval, "等待审批 · \(toolName)")
                }
                if age < 30 {
                    return (.working, "正在执行 · \(toolName)")
                }
            }
            if line.contains("\"stop_reason\":\"end_turn\"") {
                return (.completed, "已完成")
            }
        }
        return age < 15 ? (.working, "正在推理中...") : (.completed, "已完成")
    }

    // MARK: - Codex (~/.codex/sessions/YYYY/MM/DD/*.jsonl)

    private func scanCodexSessions(since cutoff: Date, now: Date, seenPaths: inout Set<String>) -> [AITaskItem] {
        let sessionsDir = homeDirectory.appendingPathComponent(".codex/sessions")
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsDir,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [AITaskItem] = []
        for case let file as URL in enumerator where file.pathExtension == "jsonl" {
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
            let title = data.title ?? "Codex 会话"
            let state: AITaskState = age < 20 ? .working : .completed
            let detail = age < 20 ? "正在执行代码任务" : "已完成"

            items.append(AITaskItem(
                id: "watch-codex-\(file.deletingPathExtension().lastPathComponent)",
                tool: .codex,
                title: title,
                detail: detail,
                state: state,
                updatedAt: modDate
            ))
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
                    id: "watch-dsh-\(sessionID)",
                    tool: .dsh,
                    title: info?.title ?? fallbackTitle,
                    detail: working ? "正在执行任务" : "已完成",
                    state: working ? .working : .completed,
                    updatedAt: modDate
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
