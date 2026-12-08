import DeskVeilCore
import Foundation

// MARK: - CLI Entrypoint for deskveil-mcp
// Supports:
//   1. `deskveil-mcp [serve]`                 -> Stdio JSON-RPC 2.0 MCP Server
//   2. `deskveil-mcp hook --tool <t> --event <e>` -> Claude Code / CLI hook adapter (reads stdin JSON)
//   3. `deskveil-mcp report --tool <t> --title <title> --detail <d> --state <s> [--session <id>]`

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
    case "serve":
        runMCPServer(port: port)
        exit(0)
    case "--help", "-h":
        printUsage()
        exit(0)
    default:
        runMCPServer(port: port)
        exit(0)
    }
} else {
    runMCPServer(port: port)
}

func printUsage() {
    let usage = """
    deskveil-mcp — Local MCP Server & Hook Reporter for DeskVeil

    Usage:
      deskveil-mcp [serve]
      deskveil-mcp hook --tool claude-code --event PreToolUse
      deskveil-mcp report --tool codex --title "Build" --detail "Running tests" --state working [--session id]
    """
    print(usage)
}

// MARK: - HTTP Push Helper (Loopback Only)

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

// MARK: - Report Subcommand

func flagValue(_ name: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: name), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

func runReportMode(args: [String], port: UInt16) {
    if args.contains("--help") || args.contains("-h") {
        printUsage()
        return
    }
    let tool = flagValue("--tool", in: args) ?? "mcp"
    let title = flagValue("--title", in: args) ?? "AI 编程任务"
    let detail = flagValue("--detail", in: args) ?? "运行中"
    let state = flagValue("--state", in: args) ?? "working"
    let session = flagValue("--session", in: args) ?? "\(tool)-\(ProcessInfo.processInfo.processIdentifier)"

    let payload = AIStatusPayload(
        sessionId: session,
        tool: tool,
        title: title,
        detail: detail,
        state: state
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
    let cwd = (json["cwd"] as? String) ?? FileManager.default.currentDirectoryPath
    let projectName = URL(fileURLWithPath: cwd).lastPathComponent
    let toolName = (json["tool_name"] as? String) ?? ""
    let message = (json["message"] as? String) ?? ""

    let state: String
    let detail: String

    switch event {
    case "Notification":
        let needsApproval = message.lowercased().contains("permission")
            || message.lowercased().contains("approv")
            || message.contains("审批")
            || message.contains("确认")
        state = needsApproval ? "waiting_approval" : "working"
        detail = message.isEmpty ? "等待用户确认" : message
    case "PreToolUse":
        state = "working"
        detail = toolName.isEmpty ? "正在调用工具..." : "正在执行 · \(toolName)"
    case "PostToolUse":
        state = "working"
        detail = toolName.isEmpty ? "工具执行完成，继续推理..." : "已完成 \(toolName)，继续处理中"
    case "Stop":
        state = "completed"
        detail = "本轮任务已完成"
    default:
        state = "working"
        detail = event
    }

    let payload = AIStatusPayload(
        sessionId: sessionId,
        tool: tool,
        title: projectName.isEmpty ? "Claude Code 会话" : projectName,
        detail: detail,
        state: state
    )
    postStatus(payload, port: port)
}

// MARK: - Stdio JSON-RPC 2.0 MCP Server

func runMCPServer(port: UInt16) {
    while let line = readLine(strippingNewline: true) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { continue }
        guard let data = trimmed.data(using: .utf8),
              let req = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            continue
        }
        handleMCPRequest(req, port: port)
    }
}

func sendJSONRPC(_ dict: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: dict),
          let str = String(data: data, encoding: .utf8) else {
        return
    }
    FileHandle.standardOutput.write(Data((str + "\n").utf8))
}

func handleMCPRequest(_ req: [String: Any], port: UInt16) {
    let method = (req["method"] as? String) ?? ""
    let id = req["id"]

    // Notifications do not require a response
    if id == nil {
        return
    }

    switch method {
    case "initialize":
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "result": [
                "protocolVersion": "2024-11-05",
                "capabilities": [
                    "tools": [:]
                ],
                "serverInfo": [
                    "name": "deskveil-mcp",
                    "version": "1.0.0"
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
                "name": "report_task_status",
                "description": "Report live AI coding task progress to the DeskVeil lock screen overlay.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": ["type": "string", "description": "Unique session or task ID"],
                        "tool": ["type": "string", "description": "Tool identifier (claude-code, codex, antigravity, cursor, gemini-cli, opencode, kimi-code, dsh, mcp). If this MCP server runs inside DeepSeek Harness (DSH), always pass \"dsh\"."],
                        "title": ["type": "string", "description": "Short task title or repository name"],
                        "detail": ["type": "string", "description": "Current step or status detail"],
                        "state": ["type": "string", "enum": ["working", "waiting_approval", "completed", "error", "idle"]]
                    ],
                    "required": ["title", "detail", "state"]
                ]
            ],
            [
                "name": "request_approval_alert",
                "description": "Highlight an urgent approval reminder on the DeskVeil lock screen.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": ["type": "string"],
                        "tool": ["type": "string"],
                        "title": ["type": "string", "description": "Task or project title"],
                        "action": ["type": "string", "description": "Action waiting for approval (e.g. Bash command or file edit)"]
                    ],
                    "required": ["title", "action"]
                ]
            ],
            [
                "name": "clear_task_status",
                "description": "Remove a completed or dismissed task card from the DeskVeil lock screen.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "session_id": ["type": "string"]
                    ],
                    "required": ["session_id"]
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
        case "report_task_status":
            let sessionId = (arguments["session_id"] as? String) ?? "mcp-default"
            let tool = (arguments["tool"] as? String) ?? "mcp"
            let title = (arguments["title"] as? String) ?? "AI 任务"
            let detail = (arguments["detail"] as? String) ?? "运行中"
            let state = (arguments["state"] as? String) ?? "working"
            postStatus(
                AIStatusPayload(sessionId: sessionId, tool: tool, title: title, detail: detail, state: state),
                port: port
            )
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "已同步任务状态到 DeskVeil 锁屏: [\(state)] \(title)"]]
                ]
            ])

        case "request_approval_alert":
            let sessionId = (arguments["session_id"] as? String) ?? "mcp-approval"
            let tool = (arguments["tool"] as? String) ?? "mcp"
            let title = (arguments["title"] as? String) ?? "等待审批"
            let action = (arguments["action"] as? String) ?? "需要人工确认"
            postStatus(
                AIStatusPayload(
                    sessionId: sessionId,
                    tool: tool,
                    title: title,
                    detail: "等待审批 · \(action)",
                    state: "waiting_approval"
                ),
                port: port
            )
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "已在 DeskVeil 锁屏弹出审批提醒: \(action)"]]
                ]
            ])

        case "clear_task_status":
            let sessionId = (arguments["session_id"] as? String) ?? "mcp-default"
            deleteStatus(sessionId: sessionId, port: port)
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "result": [
                    "content": [["type": "text", "text": "已移除任务卡片: \(sessionId)"]]
                ]
            ])

        default:
            sendJSONRPC([
                "jsonrpc": "2.0",
                "id": id!,
                "error": ["code": -32601, "message": "Unknown tool: \(name)"]
            ])
        }

    default:
        sendJSONRPC([
            "jsonrpc": "2.0",
            "id": id!,
            "error": ["code": -32601, "message": "Method not found: \(method)"]
        ])
    }
}
