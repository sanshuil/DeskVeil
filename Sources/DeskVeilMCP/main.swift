import DeskVeilCore
import Foundation

// MARK: - CLI Entrypoint for deskveil-mcp
//
// Primary interface (mirrors slipout.app/integrate.md so the same hook recipes work):
//   deskveil-mcp running "<Title>" [--id <id>] [--detail <d>]
//   deskveil-mcp waiting "<Title>" [--id <id>] [--detail <d>]
//   deskveil-mcp done    "<Title>" [--id <id>]
//   deskveil-mcp fail    "<Title>" [--id <id>] [--detail <d>]
//   deskveil-mcp clear   --id <id>
//   deskveil-mcp mcp | serve   -> stdio JSON-RPC 2.0 MCP server
//
// Legacy aliases (kept so older injected configs keep working):
//   deskveil-mcp hook --tool <t> --event <e>    (Claude Code hook adapter, reads stdin JSON)
//   deskveil-mcp report --tool <t> --title <t> --detail <d> --state <s> [--session <id>]

let args = Array(CommandLine.arguments.dropFirst())
let port = UInt16(ProcessInfo.processInfo.environment["DESKVEIL_PORT"] ?? "") ?? DeskVeilSettings.defaultPort

if let first = args.first {
    switch first {
    case "hook":
        runHookMode(args: Array(args.dropFirst()), port: port)
        exit(0)
    case "report":
        runReportMode(args: Array(args.dropFirst()), port: port)
        exit(0)
    case "serve", "mcp":
        runMCPServer(port: port)
        exit(0)
    case "running", "waiting", "done", "fail":
        runVerb(first, args: Array(args.dropFirst()), port: port)
        exit(0)
    case "clear":
        runClear(Array(args.dropFirst()), port: port)
        exit(0)
    case "--help", "-h", "help":
        printUsage()
        exit(0)
    default:
        // Be forgiving: an unknown first token is treated as a title with state "running"
        // only when it is not a flag; otherwise start the MCP server.
        if first.hasPrefix("-") {
            runMCPServer(port: port)
        } else {
            runVerb("running", args: args, port: port)
        }
        exit(0)
    }
} else {
    runMCPServer(port: port)
}

func printUsage() {
    let usage = """
    deskveil-mcp — Local status helper for DeskVeil (lock-screen live status)

    Usage:
      deskveil-mcp running "<Title>" [--id <id>] [--detail <text>]
      deskveil-mcp waiting "<Title>" [--id <id>] [--detail <text>]
      deskveil-mcp done    "<Title>" [--id <id>]
      deskveil-mcp fail    "<Title>" [--id <id>] [--detail <text>]
      deskveil-mcp clear   --id <id>
      deskveil-mcp mcp | serve          (stdio MCP server)
      deskveil-mcp hook --tool <t> --event <e>   (Claude Code hook adapter)

    Titles are privacy-safe: keep them short (max 44 chars), never pass secrets or full paths.
    """
    print(usage)
}

// MARK: - HTTP Push Helpers (Loopback Only)

private final class DeliveryBox: @unchecked Sendable {
    var delivered = false
}

@discardableResult
func postStatus(_ payload: AIStatusPayload, port: UInt16, timeout: TimeInterval = 0.5) -> Bool {
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/status"),
          let body = try? JSONEncoder().encode(payload) else {
        return false
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    request.timeoutInterval = timeout

    let box = DeliveryBox()
    let sem = DispatchSemaphore(value: 0)
    let task = URLSession.shared.dataTask(with: request) { _, response, error in
        if error == nil, let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            box.delivered = true
        }
        sem.signal()
    }
    task.resume()
    _ = sem.wait(timeout: .now() + timeout)
    return box.delivered
}

@discardableResult
func deleteStatus(sessionId: String, port: UInt16, timeout: TimeInterval = 0.5) -> Bool {
    let encoded = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/status/\(encoded)") else {
        return false
    }
    var request = URLRequest(url: url)
    request.httpMethod = "DELETE"
    request.timeoutInterval = timeout

    let box = DeliveryBox()
    let sem = DispatchSemaphore(value: 0)
    let task = URLSession.shared.dataTask(with: request) { _, response, error in
        if error == nil, let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
            box.delivered = true
        }
        sem.signal()
    }
    task.resume()
    _ = sem.wait(timeout: .now() + timeout)
    return box.delivered
}

// MARK: - Shared helpers

func flagValue(_ name: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

/// Joins the bare words of a verb command into its title, skipping flags and their values
/// (`running "Build" --id b --detail x` → "Build").
func positionalTitle(in args: [String]) -> String {
    var words: [String] = []
    var skipNext = false
    for arg in args {
        if skipNext {
            skipNext = false
            continue
        }
        if arg.hasPrefix("--") {
            skipNext = true
            continue
        }
        if arg.hasPrefix("-") { continue }
        words.append(arg)
    }
    return words.joined(separator: " ")
}

/// Normalizes every accepted state spelling to the canonical wire values.
func canonicalState(_ raw: String) -> String {
    switch raw.lowercased() {
    case "running", "working": return "working"
    case "waiting", "waiting_approval", "awaiting", "approval": return "waiting_approval"
    case "done", "completed", "complete", "finished", "success": return "completed"
    case "fail", "failed", "failure", "error": return "error"
    case "idle": return "idle"
    default: return "working"
    }
}

/// Privacy-safe title: collapses whitespace, replaces the home path with `~`, caps at 44 chars.
func sanitizeTitle(_ raw: String) -> String {
    var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
        text = text.replacingOccurrences(of: home, with: "~")
    }
    text = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    if text.count > 44 { text = String(text.prefix(43)) + "…" }
    return text
}

/// Session id for one MCP server process: a stable per-process id so that agents that
/// omit `task_id` still get one card per agent process instead of sharing "mcp-default".
let processTaskID = "mcp-\(ProcessInfo.processInfo.processIdentifier)"

// MARK: - Verb Subcommands (running / waiting / done / fail)

func runVerb(_ verb: String, args: [String], port: UInt16) {
    if args.contains("--help") || args.contains("-h") || args.isEmpty {
        printUsage()
        return
    }
    let title = sanitizeTitle(positionalTitle(in: args))
    let id = flagValue("--id", in: args) ?? flagValue("--session", in: args) ?? "task"
    let detail = flagValue("--detail", in: args) ?? defaultDetail(for: canonicalState(verb))
    let payload = AIStatusPayload(
        sessionId: id,
        tool: ProcessInspector.detectHostTool(),
        title: title, // empty = keep the title already shown for this session
        detail: detail,
        state: canonicalState(verb),
        source: "mcp"
    )
    postStatus(payload, port: port)
}

func runClear(_ args: [String], port: UInt16) {
    if args.contains("--help") || args.contains("-h") {
        printUsage()
        return
    }
    guard let id = flagValue("--id", in: args) ?? flagValue("--session", in: args) else {
        FileHandle.standardError.write(Data("deskveil-mcp clear: --id <id> is required\n".utf8))
        exit(2)
    }
    deleteStatus(sessionId: id, port: port)
}

func defaultDetail(for state: String) -> String {
    switch state {
    case "working": return "运行中"
    case "waiting_approval": return "等待用户确认"
    case "completed": return "已完成"
    case "error": return "执行失败"
    default: return "运行中"
    }
}

// MARK: - Report Subcommand (legacy)

func runReportMode(args: [String], port: UInt16) {
    if args.contains("--help") || args.contains("-h") {
        printUsage()
        return
    }
    let tool = flagValue("--tool", in: args) ?? "mcp"
    let title = flagValue("--title", in: args) ?? "AI 编程任务"
    let detail = flagValue("--detail", in: args) ?? "运行中"
    let state = canonicalState(flagValue("--state", in: args) ?? "working")
    let session = flagValue("--session", in: args) ?? "\(tool)-\(ProcessInfo.processInfo.processIdentifier)"

    let payload = AIStatusPayload(
        sessionId: session,
        tool: tool,
        title: title,
        detail: detail,
        state: state,
        source: "mcp"
    )
    postStatus(payload, port: port)
}

// MARK: - Hook Subcommand (Claude Code)

func runHookMode(args: [String], port: UInt16) {
    if args.contains("--help") || args.contains("-h") {
        printUsage()
        return
    }
    let tool = flagValue("--tool", in: args) ?? "claude-code"
    let event = flagValue("--event", in: args) ?? "PreToolUse"

    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    let json = (try? JSONSerialization.jsonObject(with: stdinData) as? [String: Any]) ?? [:]

    let sessionId = (json["session_id"] as? String) ?? "\(tool)-default"
    let toolName = (json["tool_name"] as? String) ?? ""
    let toolInput = (json["tool_input"] as? [String: Any]) ?? [:]
    let message = (json["message"] as? String) ?? ""
    let matcher = (json["matcher"] as? String) ?? ""
    let notificationType = (json["notification_type"] as? String) ?? ""

    // Title: only a substantive user prompt supplies a session title; stub follow-ups
    // ("好的", "继续", "/model") send empty string so DeskVeil keeps the existing title.
    var title = ""
    var state = "working"
    var detail = ""

    switch event {
    case "UserPromptSubmit":
        let prompt = (json["prompt"] as? String) ?? ""
        if let cleaned = SessionHeuristics.cleanPromptTitle(prompt),
           SessionHeuristics.isSubstantiveOpening(cleaned) {
            title = sanitizeTitle(cleaned)
        }
        detail = "已接收任务"
    case "PermissionRequest":
        state = "waiting_approval"
        let hint = summarizeToolAction(toolName: toolName, toolInput: toolInput)
        detail = hint.isEmpty ? "等待审批 · 需要人工确认" : "等待审批 · \(hint)"
    case "Notification":
        let lower = message.lowercased()
        let kind = notificationType.isEmpty ? matcher : notificationType
        let needsApproval = kind == "permission_prompt"
            || matcher == "permission_prompt"
            || lower.contains("permission")
            || lower.contains("approv")
            || message.contains("审批")
            || message.contains("确认")
        if needsApproval {
            state = "waiting_approval"
            detail = "等待审批 · \(message.isEmpty ? "需要人工确认" : sanitizeTitle(message))"
        } else if kind == "idle_prompt" || matcher == "idle_prompt"
                    || lower.contains("idle") || lower.contains("completed") || lower.contains("finished")
                    || message.contains("完成") {
            state = "completed"
            detail = "本轮已完成"
        } else {
            // Unrelated notification (e.g. auth success): do not overwrite an active task.
            return
        }
    case "PreToolUse":
        let hint = summarizeToolAction(toolName: toolName, toolInput: toolInput)
        detail = hint.isEmpty ? "正在调用工具..." : "正在执行 · \(hint)"
    case "PostToolUse":
        detail = toolName.isEmpty ? "工具执行完成，继续推理..." : "已完成 \(toolName)，继续处理中"
    case "PostToolUseFailure":
        detail = toolName.isEmpty ? "工具调用异常，正在重试..." : "工具异常 · \(toolName)"
    case "SubagentStop":
        // A subagent finishing does not end the parent session; keep the main card active.
        state = "working"
        detail = "子代理已完成，继续处理中"
    case "Stop":
        state = "completed"
        detail = "本轮任务已完成"
    case "SessionEnd":
        deleteStatus(sessionId: sessionId, port: port)
        return
    default:
        detail = event
    }

    postStatus(
        AIStatusPayload(
            sessionId: sessionId,
            tool: tool,
            title: title,
            detail: detail,
            state: state,
            source: "hook"
        ),
        port: port
    )
}

/// Produces a privacy-safe short hint for a hook's tool call without exposing full paths or secrets.
func summarizeToolAction(toolName: String, toolInput: [String: Any]) -> String {
    guard !toolName.isEmpty else { return "" }
    let lower = toolName.lowercased()
    if lower == "bash" || lower == "run_command" || lower == "execute_command" {
        if let rawCmd = (toolInput["command"] as? String) ?? (toolInput["cmd"] as? String) {
            let tokens = rawCmd
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
                // Skip leading KEY=VALUE env assignments so secrets never reach the lock screen.
                .drop(while: { $0.contains("=") && !$0.hasPrefix("-") })
            if let first = tokens.first {
                let exe = (first as NSString).lastPathComponent
                let sub = tokens.dropFirst().first.flatMap { token -> String? in
                    if token.hasPrefix("-") || token.contains("/") || token.contains("=") { return nil }
                    return token
                }
                let brief = sub.map { "\(exe) \($0)" } ?? exe
                return sanitizeTitle("\(toolName) (\(brief))")
            }
        }
    } else if lower == "edit" || lower == "write" || lower == "read"
                || lower == "multiedit" || lower == "notebookedit" {
        if let path = (toolInput["file_path"] as? String)
            ?? (toolInput["path"] as? String)
            ?? (toolInput["notebook_path"] as? String),
           !path.isEmpty {
            let base = (path as NSString).lastPathComponent
            if !base.isEmpty {
                return sanitizeTitle("\(toolName) · \(base)")
            }
        }
    }
    return sanitizeTitle(toolName)
}

// MARK: - Stdio JSON-RPC 2.0 MCP Server

private final class MCPServerTracker {
    struct ActiveTask {
        let tool: String
        let title: String
    }

    var activeTasks: [String: ActiveTask] = [:]

    func record(taskID: String, tool: String, title: String, state: String) {
        if state == "working" || state == "waiting_approval" {
            let keptTitle = title.isEmpty ? (activeTasks[taskID]?.title ?? "") : title
            activeTasks[taskID] = ActiveTask(tool: tool, title: keptTitle)
        } else {
            activeTasks.removeValue(forKey: taskID)
        }
    }

    func remove(taskID: String) {
        activeTasks.removeValue(forKey: taskID)
    }

    func finalizeAllOnDisconnect(port: UInt16) {
        for (taskID, info) in activeTasks {
            postStatus(
                AIStatusPayload(
                    sessionId: taskID,
                    tool: info.tool,
                    title: info.title,
                    detail: "会话已断开",
                    state: "completed",
                    source: "mcp"
                ),
                port: port,
                timeout: 0.3
            )
        }
        activeTasks.removeAll()
    }
}

func runMCPServer(port: UInt16) {
    let hostTool = ProcessInspector.detectHostTool()
    let tracker = MCPServerTracker()
    defer {
        tracker.finalizeAllOnDisconnect(port: port)
    }
    while let line = readLine(strippingNewline: true) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        guard let data = trimmed.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }
        handleMCPRequest(req, port: port, hostTool: hostTool, tracker: tracker)
    }
}

func sendJSONRPC(_ dict: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: dict),
          let str = String(data: data, encoding: .utf8) else {
        return
    }
    FileHandle.standardOutput.write(Data((str + "\n").utf8))
}

private func handleMCPRequest(_ req: [String: Any], port: UInt16, hostTool: String, tracker: MCPServerTracker) {
    let method = (req["method"] as? String) ?? ""
    let id = req["id"]

    // Notifications do not require a response
    if id == nil {
        return
    }

    switch method {
    case "initialize":
        let params = (req["params"] as? [String: Any]) ?? [:]
        let requested = (params["protocolVersion"] as? String) ?? ""
        let version: String
        switch requested {
        case "2025-06-18", "2025-03-26", "2024-11-05": version = requested
        default: version = "2025-06-18"
        }
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "result": [
                "protocolVersion": version,
                "capabilities": [
                    "tools": [:]
                ],
                "serverInfo": [
                    "name": "deskveil-mcp",
                    "version": "2.1.0"
                ],
                "instructions": "DeskVeil displays your live task progress on the user's macOS lock screen. Call update_lock_status(state='running', summary='<short task>') when starting a multi-step task, state='waiting' whenever blocked on user approval or input, and state='done' or 'failed' when finished. Keep summary <= 44 chars and never include secrets or full paths."
            ]
        ])

    case "ping":
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "result": [:]
        ])

    case "tools/list":
        let nonDestructiveAnnotations: [String: Any] = [
            "readOnlyHint": false,
            "destructiveHint": false,
            "idempotentHint": true,
            "openWorldHint": false
        ]
        let tools: [[String: Any]] = [
            [
                "name": "update_lock_status",
                "description": "Update this agent's live status on the DeskVeil lock screen. Call when a task starts, while it runs, when you need the user's approval, and when it finishes or fails.",
                "annotations": nonDestructiveAnnotations,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "state": [
                            "type": "string",
                            "enum": ["running", "waiting", "done", "failed"],
                            "description": "running = working; waiting = blocked on user approval; done = finished; failed = errored"
                        ],
                        "summary": ["type": "string", "description": "Short privacy-safe task title (max 44 chars; no secrets, no full file paths)"],
                        "detail": ["type": "string", "description": "Optional short status detail (e.g. current tool or action awaiting approval)"],
                        "task_id": ["type": "string", "description": "Stable session or task identifier; omit to reuse this server's default"]
                    ],
                    "required": ["state"]
                ]
            ],
            [
                "name": "clear_lock_status",
                "description": "Remove this agent's status card from the DeskVeil lock screen.",
                "annotations": nonDestructiveAnnotations,
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "task_id": ["type": "string", "description": "Identifier of the card to remove; omit to clear this server's default card"]
                    ]
                ]
            ]
        ]
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "result": ["tools": tools]
        ])

    case "tools/call":
        let params = (req["params"] as? [String: Any]) ?? [:]
        let name = (params["name"] as? String) ?? ""
        let arguments = (params["arguments"] as? [String: Any]) ?? [:]

        switch name {
        case "update_lock_status", "report_task_status":
            let taskID = (arguments["task_id"] as? String) ?? (arguments["session_id"] as? String) ?? processTaskID
            let tool = (arguments["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? hostTool
            let summary = (arguments["summary"] as? String) ?? (arguments["title"] as? String) ?? ""
            let cleanSummary = sanitizeTitle(summary)
            let state = canonicalState((arguments["state"] as? String) ?? "working")
            let detail = (arguments["detail"] as? String).flatMap { $0.isEmpty ? nil : sanitizeTitle($0) } ?? defaultDetail(for: state)
            let delivered = postStatus(
                AIStatusPayload(
                    sessionId: taskID,
                    tool: tool,
                    title: cleanSummary,
                    detail: detail,
                    state: state,
                    source: "mcp"
                ),
                port: port
            )
            if delivered {
                tracker.record(taskID: taskID, tool: tool, title: cleanSummary, state: state)
            }
            let text = delivered
                ? "DeskVeil lock screen updated: [\(state)] \(cleanSummary.isEmpty ? taskID : cleanSummary)"
                : "DeskVeil app is not running on 127.0.0.1:\(port); status not delivered"
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": text]],
                    "isError": false
                ]
            ])

        case "request_approval_alert":
            let taskID = (arguments["session_id"] as? String) ?? (arguments["task_id"] as? String) ?? processTaskID
            let tool = (arguments["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? hostTool
            let title = sanitizeTitle((arguments["title"] as? String) ?? "")
            let action = (arguments["action"] as? String) ?? "需要人工确认"
            let delivered = postStatus(
                AIStatusPayload(
                    sessionId: taskID,
                    tool: tool,
                    title: title,
                    detail: "等待审批 · \(sanitizeTitle(action))",
                    state: "waiting_approval",
                    source: "mcp"
                ),
                port: port
            )
            if delivered {
                tracker.record(taskID: taskID, tool: tool, title: title, state: "waiting_approval")
            }
            let text = delivered
                ? "DeskVeil lock screen: approval requested for \(action)"
                : "DeskVeil app is not running on 127.0.0.1:\(port); approval alert not delivered"
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": text]],
                    "isError": false
                ]
            ])

        case "clear_lock_status", "clear_task_status":
            let taskID = (arguments["task_id"] as? String) ?? (arguments["session_id"] as? String) ?? processTaskID
            let delivered = deleteStatus(sessionId: taskID, port: port)
            tracker.remove(taskID: taskID)
            let text = delivered
                ? "Removed lock screen card: \(taskID)"
                : "DeskVeil app is not running on 127.0.0.1:\(port); clear not delivered"
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": text]],
                    "isError": false
                ]
            ])

        default:
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "error": ["code": -32601, "message": "Unknown tool: \(name)"]
            ])
        }

    case "resources/list":
        sendJSONRPC(["jsonrpc": "2.0", "id": id!, "result": ["resources": []]])

    case "prompts/list":
        sendJSONRPC(["jsonrpc": "2.0", "id": id!, "result": ["prompts": []]])

    default:
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "error": ["code": -32601, "message": "Method not found: \(method)"]
        ])
    }
}

// MARK: - Host agent detection (parent process chain)

enum ProcessInspector {
    /// Walks the parent process chain (skipping shells and `node`/`env` launchers) and maps the
    /// first recognisable agent command line to an AIToolKind raw value. Falls back to "mcp".
    /// An explicit DESKVEIL_TOOL environment variable always wins.
    static func detectHostTool() -> String {
        if let explicit = ProcessInfo.processInfo.environment["DESKVEIL_TOOL"], !explicit.isEmpty {
            return explicit
        }
        var pid = ProcessInfo.processInfo.processIdentifier
        for _ in 0..<10 {
            guard let ppid = parentPID(of: pid), ppid > 1 else { break }
            if let command = commandLine(of: ppid), let tool = toolKind(matching: command) {
                return tool
            }
            pid = ppid
        }
        return "mcp"
    }

    /// Maps a lowercased command line to an AIToolKind raw value, or nil for bare shells.
    /// Interpreters (`node`, `python`, `python3`, `bun`, `deno`) inspect their script arguments
    /// instead of being skipped, because CLI agents like Claude Code and Gemini CLI run under them.
    static func toolKind(matching commandLine: String) -> String? {
        let tokens = commandLine.lowercased().split(separator: " ").map(String.init)
        guard let first = tokens.first else { return nil }
        let base = (first as NSString).lastPathComponent
        let pureShells: Set<String> = ["sh", "bash", "zsh", "dash", "fish", "env", "exec"]
        if pureShells.contains(base) { return nil }

        let interpreters: Set<String> = ["node", "python", "python3", "bun", "deno"]
        let inspectTokens: [String]
        if interpreters.contains(base) {
            // Skip flags (e.g. `--no-warnings`) and inspect the script / package path tokens.
            inspectTokens = tokens.dropFirst().filter { !$0.hasPrefix("-") }
        } else {
            inspectTokens = [first] + tokens.dropFirst().prefix(2)
        }

        let fullLower = commandLine.lowercased()
        if fullLower.contains("deepseek harness") { return "dsh" }

        // Match against path components / executable basenames rather than arbitrary substrings
        // so usernames or unrelated folders (e.g. `/Users/palma/...`) cannot misattribute tools.
        let componentMatchers: [(Set<String>, String)] = [
            (["claude", "claude-code"], "claude-code"),
            (["codex"], "codex"),
            (["antigravity", "antigravity-cli"], "antigravity"),
            (["cursor", "cursor.app"], "cursor"),
            (["gemini", "gemini-cli"], "gemini-cli"),
            (["opencode"], "opencode"),
            (["kimi", "kimi-code", "kimi-cli"], "kimi-code"),
            (["dsh", "dsh-mcp-client"], "dsh"),
            (["alma", "alma.app"], "alma"),
        ]
        for token in inspectTokens {
            let parts = token.split(separator: "/").map(String.init)
            for (names, kind) in componentMatchers {
                if parts.contains(where: { names.contains($0) }) {
                    return kind
                }
            }
        }
        return nil
    }

    /// kinfo_proc lookup for a pid's parent.
    static func parentPID(of pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ppid
    }

    /// KERN_PROCARGS2 layout: argc (Int32, little-endian), exec path, NUL padding, argv strings.
    static func commandLine(of pid: pid_t) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size: Int = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size >= MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size >= MemoryLayout<Int32>.size else { return nil }
        let argc = Int(Int32(buffer[0]) | Int32(buffer[1]) << 8 | Int32(buffer[2]) << 16 | Int32(buffer[3]) << 24)
        let segments = buffer[MemoryLayout<Int32>.size..<size]
            .split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        guard !segments.isEmpty else { return nil }
        return segments.prefix(max(1, argc + 1)).joined(separator: " ")
    }
}
