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

func postStatus(_ payload: AIStatusPayload, port: UInt16) {
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/status"),
          let body = try? JSONEncoder().encode(payload) else {
        return
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = body
    request.timeoutInterval = 1.5

    let sem = DispatchSemaphore(value: 0)
    let task = URLSession.shared.dataTask(with: request) { _, _, _ in
        sem.signal()
    }
    task.resume()
    _ = sem.wait(timeout: .now() + 1.5)
}

func deleteStatus(sessionId: String, port: UInt16) {
    let encoded = sessionId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionId
    guard let url = URL(string: "http://127.0.0.1:\(port)/api/status/\(encoded)") else {
        return
    }
    var request = URLRequest(url: url)
    request.httpMethod = "DELETE"
    request.timeoutInterval = 1.5

    let sem = DispatchSemaphore(value: 0)
    let task = URLSession.shared.dataTask(with: request) { _, _, _ in
        sem.signal()
    }
    task.resume()
    _ = sem.wait(timeout: .now() + 1.5)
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
    let message = (json["message"] as? String) ?? ""
    let matcher = (json["matcher"] as? String) ?? ""

    // Title: only the first user prompt is a trustworthy, privacy-safe session title.
    // Every other event sends an empty title, which tells DeskVeil to keep the existing one.
    var title = ""
    var state = "working"
    var detail = ""

    switch event {
    case "UserPromptSubmit":
        let prompt = (json["prompt"] as? String) ?? ""
        title = sanitizeTitle(prompt)
        detail = "已接收任务"
    case "Notification":
        let lower = message.lowercased()
        let needsApproval = matcher == "permission_prompt"
            || lower.contains("permission")
            || lower.contains("approv")
            || message.contains("审批")
            || message.contains("确认")
        if needsApproval {
            state = "waiting_approval"
            detail = "等待审批 · \(message.isEmpty ? "需要人工确认" : sanitizeTitle(message))"
        } else if lower.contains("idle") || lower.contains("completed") || lower.contains("finished")
                    || message.contains("完成") {
            state = "completed"
            detail = "本轮已完成"
        } else {
            // Unrelated notification (e.g. auth success): do not overwrite an active task.
            return
        }
    case "PreToolUse":
        detail = toolName.isEmpty ? "正在调用工具..." : "正在执行 · \(toolName)"
    case "PostToolUse":
        detail = toolName.isEmpty ? "工具执行完成，继续推理..." : "已完成 \(toolName)，继续处理中"
    case "Stop", "SubagentStop":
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

// MARK: - Stdio JSON-RPC 2.0 MCP Server

func runMCPServer(port: UInt16) {
    let hostTool = ProcessInspector.detectHostTool()
    while let line = readLine(strippingNewline: true) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        guard let data = trimmed.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }
        handleMCPRequest(req, port: port, hostTool: hostTool)
    }
}

func sendJSONRPC(_ dict: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: dict),
          let str = String(data: data, encoding: .utf8) else {
        return
    }
    FileHandle.standardOutput.write(Data((str + "\n").utf8))
}

func handleMCPRequest(_ req: [String: Any], port: UInt16, hostTool: String) {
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
                    "version": "2.0.0"
                ]
            ]
        ])

    case "ping":
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "result": [:]
        ])

    case "tools/list":
        let tools: [[String: Any]] = [
            [
                "name": "update_lock_status",
                "description": "Update this agent's live status on the DeskVeil lock screen. Call when a task starts, while it runs, when you need the user's approval, and when it finishes or fails.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "state": [
                            "type": "string",
                            "enum": ["running", "waiting", "done", "failed"],
                            "description": "running = working; waiting = blocked on user approval; done = finished; failed = errored"
                        ],
                        "summary": ["type": "string", "description": "Short privacy-safe task title (max 44 chars; no secrets, no full file paths)"],
                        "task_id": ["type": "string", "description": "Stable session or task identifier; omit to reuse this server's default"]
                    ],
                    "required": ["state"]
                ]
            ],
            [
                "name": "clear_lock_status",
                "description": "Remove this agent's status card from the DeskVeil lock screen.",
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
            let detail = (arguments["detail"] as? String) ?? defaultDetail(for: canonicalState((arguments["state"] as? String) ?? "working"))
            let state = canonicalState((arguments["state"] as? String) ?? "working")
            postStatus(
                AIStatusPayload(
                    sessionId: taskID,
                    tool: tool,
                    title: sanitizeTitle(summary),
                    detail: detail,
                    state: state,
                    source: "mcp"
                ),
                port: port
            )
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "DeskVeil lock screen updated: [\(state)] \(summary.isEmpty ? taskID : summary)"]],
                    "isError": false
                ]
            ])

        case "request_approval_alert":
            let taskID = (arguments["session_id"] as? String) ?? (arguments["task_id"] as? String) ?? processTaskID
            let tool = (arguments["tool"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? hostTool
            let title = (arguments["title"] as? String) ?? ""
            let action = (arguments["action"] as? String) ?? "需要人工确认"
            postStatus(
                AIStatusPayload(
                    sessionId: taskID,
                    tool: tool,
                    title: sanitizeTitle(title),
                    detail: "等待审批 · \(sanitizeTitle(action))",
                    state: "waiting_approval",
                    source: "mcp"
                ),
                port: port
            )
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "DeskVeil lock screen: approval requested for \(action)"]]
                ]
            ])

        case "clear_lock_status", "clear_task_status":
            let taskID = (arguments["task_id"] as? String) ?? (arguments["session_id"] as? String) ?? processTaskID
            deleteStatus(sessionId: taskID, port: port)
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "Removed lock screen card: \(taskID)"]]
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

    /// Maps a lowercased command line to an AIToolKind raw value, or nil for shells/launchers.
    static func toolKind(matching commandLine: String) -> String? {
        let lower = commandLine.lowercased()
        let shells = ["sh", "bash", "zsh", "dash", "fish", "env", "node", "python", "python3", "exec"]
        let base = ((lower.split(separator: " ").first.map(String.init) ?? lower) as NSString).lastPathComponent
        if shells.contains(base) { return nil }
        let patterns: [(String, String)] = [
            ("alma", "alma"),
            ("deepseek harness", "dsh"), ("dsh", "dsh"),
            ("claude", "claude-code"),
            ("codex", "codex"),
            ("antigravity", "antigravity"),
            ("cursor", "cursor"),
            ("gemini", "gemini-cli"),
            ("opencode", "opencode"),
            ("kimi", "kimi-code"),
        ]
        return patterns.first { lower.contains($0.0) }?.1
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
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        let argc = Int(Int32(buffer[0]) | Int32(buffer[1]) << 8 | Int32(buffer[2]) << 16 | Int32(buffer[3]) << 24)
        let segments = buffer[MemoryLayout<Int32>.size..<size]
            .split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        guard !segments.isEmpty else { return nil }
        return segments.prefix(max(1, argc + 1)).joined(separator: " ")
    }
}
