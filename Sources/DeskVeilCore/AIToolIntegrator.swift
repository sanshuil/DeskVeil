import Foundation

public struct AIToolIntegrationStatus: Identifiable, Equatable, Sendable {
    public let tool: AIToolKind
    public let configPath: String
    public let isDetected: Bool
    public let isConnected: Bool

    public var id: String { tool.id }

    public init(tool: AIToolKind, configPath: String, isDetected: Bool, isConnected: Bool) {
        self.tool = tool
        self.configPath = configPath
        self.isDetected = isDetected
        self.isConnected = isConnected
    }
}

public enum AIToolIntegratorError: LocalizedError {
    case invalidJSONConfig(String)
    case unsupportedTool(String)

    public var errorDescription: String? {
        switch self {
        case .invalidJSONConfig(let path):
            return "配置文件 JSON 格式无法解析: \(path)"
        case .unsupportedTool(let name):
            return "暂不支持自动注入工具: \(name)"
        }
    }
}

public final class AIToolIntegrator: Sendable {
    public let homeDirectory: URL
    public let mcpBinaryPath: String

    private static let tomlStartMarker = "# >>> DeskVeil MCP Start >>>"
    private static let tomlEndMarker = "# <<< DeskVeil MCP End <<<"

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, mcpBinaryPath: String) {
        self.homeDirectory = homeDirectory
        self.mcpBinaryPath = mcpBinaryPath
    }

    /// Resolves `deskveil-mcp` next to the running executable first, then falls back to `PATH`.
    public static func resolveMCPBinaryPath() -> String {
        if let execURL = Bundle.main.executableURL {
            let sibling = execURL.deletingLastPathComponent().appendingPathComponent("deskveil-mcp")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling.path
            }
        }
        for dir in ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":") ?? [] {
            let candidate = String(dir) + "/deskveil-mcp"
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "deskveil-mcp"
    }

    public static let managedTools: [AIToolKind] = [
        .claudeCode, .codex, .antigravity, .cursor, .geminiCLI, .openCode, .kimiCode, .dsh, .alma
    ]

    public func configURL(for tool: AIToolKind) -> URL {
        switch tool {
        case .claudeCode:
            return homeDirectory.appendingPathComponent(".claude/settings.json")
        case .codex:
            return homeDirectory.appendingPathComponent(".codex/config.toml")
        case .antigravity:
            return homeDirectory.appendingPathComponent(".gemini/antigravity/mcp_config.json")
        case .cursor:
            return homeDirectory.appendingPathComponent(".cursor/mcp.json")
        case .geminiCLI:
            return homeDirectory.appendingPathComponent(".gemini/settings.json")
        case .openCode:
            return homeDirectory.appendingPathComponent(".config/opencode/opencode.json")
        case .kimiCode:
            return homeDirectory.appendingPathComponent(".kimi/mcp.json")
        case .dsh:
            return homeDirectory.appendingPathComponent(".dsh/cordis.patch.yml")
        case .alma:
            return homeDirectory.appendingPathComponent(".config/alma/mcp.json")
        case .mcp:
            return homeDirectory.appendingPathComponent(".deskveil/mcp.json")
        }
    }

    public func scanAll() -> [AIToolIntegrationStatus] {
        Self.managedTools.map { scan(tool: $0) }
    }

    public func scan(tool: AIToolKind) -> AIToolIntegrationStatus {
        let url = configURL(for: tool)
        let dirExists = FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path)
        let fileExists = FileManager.default.fileExists(atPath: url.path)
        let isConnected = fileExists && checkIsConnected(tool: tool, url: url)
        return AIToolIntegrationStatus(
            tool: tool,
            configPath: url.path,
            isDetected: dirExists || fileExists,
            isConnected: isConnected
        )
    }

    public func setConnected(_ enable: Bool, for tool: AIToolKind) throws {
        let url = configURL(for: tool)
        let fm = FileManager.default
        if enable {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: url.path) {
                try backupFile(at: url, tool: tool)
            }
            switch tool {
            case .claudeCode:
                try injectClaudeHooks(url: url)
            case .codex:
                try injectCodexTOML(url: url)
            case .dsh:
                try injectDSHYAML(url: url)
            case .openCode:
                try injectJSONMCPServer(url: url, containerKey: "mcp", openCodeFormat: true)
            case .antigravity, .cursor, .geminiCLI, .kimiCode:
                try injectJSONMCPServer(url: url, containerKey: "mcpServers", openCodeFormat: false)
            case .alma:
                // Alma launches MCP servers outside a thread shell, so the parent-process
                // detector cannot see it. Pin the host tool explicitly.
                try injectJSONMCPServer(
                    url: url,
                    containerKey: "mcpServers",
                    openCodeFormat: false,
                    env: ["DESKVEIL_TOOL": "alma"]
                )
            case .mcp:
                throw AIToolIntegratorError.unsupportedTool(tool.rawValue)
            }
        } else {
            guard fm.fileExists(atPath: url.path) else { return }
            try backupFile(at: url, tool: tool)
            switch tool {
            case .claudeCode:
                try removeClaudeHooks(url: url)
            case .codex:
                try removeCodexTOML(url: url)
            case .dsh:
                try removeDSHYAML(url: url)
            case .openCode:
                try removeJSONMCPServer(url: url, containerKey: "mcp")
            case .antigravity, .cursor, .geminiCLI, .kimiCode, .alma:
                try removeJSONMCPServer(url: url, containerKey: "mcpServers")
            case .mcp:
                break
            }
        }
    }

    private static let maxBackupsPerTool = 10

    private func backupFile(at url: URL, tool: AIToolKind) throws {
        let fm = FileManager.default
        let backupDir = homeDirectory.appendingPathComponent(".deskveil/backups")
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)
        let stampMs = Int64((Date().timeIntervalSince1970 * 1000).rounded())
        let prefix = "\(tool.rawValue)-"
        let backupURL = backupDir.appendingPathComponent("\(prefix)\(stampMs).bak")
        if !fm.fileExists(atPath: backupURL.path) {
            try fm.copyItem(at: url, to: backupURL)
        }
        pruneOldBackups(in: backupDir, prefix: prefix)
    }

    private func pruneOldBackups(in backupDir: URL, prefix: String) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: backupDir.path) else { return }
        let matching = entries
            .filter { $0.hasPrefix(prefix) && $0.hasSuffix(".bak") }
            .sorted()
        guard matching.count > Self.maxBackupsPerTool else { return }
        for stale in matching.dropLast(Self.maxBackupsPerTool) {
            try? fm.removeItem(at: backupDir.appendingPathComponent(stale))
        }
    }

    private func checkIsConnected(tool: AIToolKind, url: URL) -> Bool {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        switch tool {
        case .claudeCode:
            return content.contains("deskveil-mcp")
        case .codex:
            return content.contains(Self.tomlStartMarker) || content.contains("[mcp_servers.deskveil]")
        case .dsh:
            return content.contains(Self.tomlStartMarker) && content.contains("deskveil-mcp")
        default:
            return content.contains("\"deskveil\"") && content.contains("deskveil-mcp")
        }
    }

    // MARK: - Claude Code Hooks Injection

    private func injectClaudeHooks(url: URL) throws {
        var root = try readJSONObject(url: url)
        var hooks = (root["hooks"] as? [String: Any]) ?? [:]

        // UserPromptSubmit supplies a real title; PermissionRequest surfaces instant approval
        // alerts; PostToolUseFailure reports tool errors; SessionEnd cleans up on exit.
        let events = [
            "UserPromptSubmit", "PreToolUse", "PostToolUse", "PostToolUseFailure",
            "PermissionRequest", "Notification", "Stop", "SessionEnd"
        ]
        let escapedPath = mcpBinaryPath.replacingOccurrences(of: "\"", with: "\\\"")
        for event in events {
            var entries = (hooks[event] as? [[String: Any]]) ?? []
            entries.removeAll { isDeskVeilHookEntry($0) }
            // Keep stdin intact so `deskveil-mcp hook` receives Claude Code's hook JSON payload
            // (session_id, prompt, tool_name, message, matcher). The helper uses a short loopback
            // timeout (0.5s) and exits 0 so it never blocks or fails the agent.
            let cmd = "if [ -x \"\(escapedPath)\" ]; then \"\(escapedPath)\" hook --tool claude-code --event \(event) >/dev/null 2>&1 || true; fi"
            let entry: [String: Any] = [
                "matcher": "",
                "hooks": [
                    [
                        "type": "command",
                        "command": cmd
                    ]
                ]
            ]
            entries.append(entry)
            hooks[event] = entries
        }

        root["hooks"] = hooks
        try writeJSONObject(root, to: url)
    }

    private func removeClaudeHooks(url: URL) throws {
        var root = try readJSONObject(url: url)
        guard var hooks = root["hooks"] as? [String: Any] else { return }
        for (event, value) in hooks {
            if var entries = value as? [[String: Any]] {
                entries.removeAll { isDeskVeilHookEntry($0) }
                if entries.isEmpty {
                    hooks.removeValue(forKey: event)
                } else {
                    hooks[event] = entries
                }
            }
        }
        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }
        try writeJSONObject(root, to: url)
    }

    private func isDeskVeilHookEntry(_ entry: [String: Any]) -> Bool {
        if let innerHooks = entry["hooks"] as? [[String: Any]] {
            return innerHooks.contains { ($0["command"] as? String)?.contains("deskveil-mcp") == true }
        }
        return false
    }

    // MARK: - Codex TOML Injection

    private func escapedDoubleQuoted(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }

    private func injectCodexTOML(url: URL) throws {
        var content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        content = stripMarkerBlock(content)
        let escaped = escapedDoubleQuoted(mcpBinaryPath)
        let block = """

        \(Self.tomlStartMarker)
        [mcp_servers.deskveil]
        command = "\(escaped)"
        args = ["serve"]
        \(Self.tomlEndMarker)
        """
        content = content.trimmingCharacters(in: .newlines) + "\n" + block + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func removeCodexTOML(url: URL) throws {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let cleaned = stripMarkerBlock(content)
        try cleaned.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Strips the marked DeskVeil block from any `#`-comment config (TOML / YAML).
    private func stripMarkerBlock(_ content: String) -> String {
        guard let startRange = content.range(of: Self.tomlStartMarker),
              let endRange = content.range(of: Self.tomlEndMarker, range: startRange.upperBound..<content.endIndex) else {
            return content
        }
        var result = content
        result.removeSubrange(startRange.lowerBound..<endRange.upperBound)
        return result.trimmingCharacters(in: .newlines) + "\n"
    }

    // MARK: - DeepSeek Harness (DSH) YAML Patch Injection
    //
    // DSH reads MCP servers from ~/.dsh/cordis.patch.yml. A stdio server entry
    // looks like:
    //   - insert:
    //       - id: deskveil
    //         name: '@deepseek-ai/dsh-mcp-client'
    //         config:
    //           serverName: deskveil
    //           transport: stdio
    //           command: ".../deskveil-mcp"
    //           args: [serve]
    // The block is wrapped in `#` comment markers so it can be removed again,
    // exactly like the Codex TOML flow (same marker constants).

    private func injectDSHYAML(url: URL) throws {
        var content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        content = stripMarkerBlock(content)
        let escaped = escapedDoubleQuoted(mcpBinaryPath)
        let block = """

        \(Self.tomlStartMarker)
        - insert:
            - id: deskveil
              name: '@deepseek-ai/dsh-mcp-client'
              config:
                serverName: deskveil
                transport: stdio
                command: "\(escaped)"
                args: [serve]
        \(Self.tomlEndMarker)
        """
        content = content.trimmingCharacters(in: .newlines) + "\n" + block + "\n"
        try content.write(to: url, atomically: true, encoding: .utf8)
    }

    private func removeDSHYAML(url: URL) throws {
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let cleaned = stripMarkerBlock(content)
        try cleaned.write(to: url, atomically: true, encoding: .utf8)
    }

    // MARK: - Generic JSON MCP Injection

    private func injectJSONMCPServer(
        url: URL,
        containerKey: String,
        openCodeFormat: Bool,
        env: [String: String]? = nil
    ) throws {
        var root = try readJSONObject(url: url)
        var servers = (root[containerKey] as? [String: Any]) ?? [:]
        if openCodeFormat {
            servers["deskveil"] = [
                "type": "local",
                "command": [mcpBinaryPath, "serve"]
            ]
        } else {
            var entry: [String: Any] = [
                "command": mcpBinaryPath,
                "args": ["serve"]
            ]
            if let env, !env.isEmpty { entry["env"] = env }
            servers["deskveil"] = entry
        }
        root[containerKey] = servers
        try writeJSONObject(root, to: url)
    }

    private func removeJSONMCPServer(url: URL, containerKey: String) throws {
        var root = try readJSONObject(url: url)
        guard var servers = root[containerKey] as? [String: Any] else { return }
        servers.removeValue(forKey: "deskveil")
        root[containerKey] = servers
        try writeJSONObject(root, to: url)
    }

    private func readJSONObject(url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        if data.isEmpty { return [:] }
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw AIToolIntegratorError.invalidJSONConfig(url.path)
        }
        return obj
    }

    private func writeJSONObject(_ obj: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Copyable Snippets for Windsurf / Trae / Cline

    public func genericMCPConfigJSON() -> String {
        let escaped = escapedDoubleQuoted(mcpBinaryPath)
        return """
        {
          "mcpServers": {
            "deskveil": {
              "command": "\(escaped)",
              "args": ["serve"]
            }
          }
        }
        """
    }

    public func oneLinePrompt() -> String {
        "请把本地 MCP 服务器 deskveil（command: \(mcpBinaryPath), args: [\"serve\"]）添加到你的 MCP 配置中，并在开始长任务、需要我审批（state: waiting）或任务完成/失败时调用 update_lock_status（可附带简短 detail 说明当前步骤），结束清理时调用 clear_lock_status。"
    }
}
