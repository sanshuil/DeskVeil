import DeskVeilCore
import Foundation

func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("FAIL: \(message)\n", stderr)
        exit(1)
    }
}

func runTests() throws {
    // 1. Password Hasher
    let record = PasswordHasher.makeRecord(password: "s3cr3t-pass!")
    expect(PasswordHasher.verify(password: "s3cr3t-pass!", against: record), "Correct password should verify")
    expect(!PasswordHasher.verify(password: "wrong-pass", against: record), "Wrong password must fail")
    print("PASS: passwordHasherRoundTrip")

    // 2. Theme Independent Intensity Memory
    var settings = DeskVeilSettings()
    expect(abs(settings.intensity(for: .frostedGlass) - 0.55) < 0.001, "Default frostedGlass intensity")
    expect(abs(settings.intensity(for: .pureTransparent) - 0.95) < 0.001, "Default pureTransparent intensity")
    settings.setIntensity(0.82, for: .frostedGlass)
    settings.setIntensity(0.05, for: .pureTransparent)
    expect(abs(settings.intensity(for: .frostedGlass) - 0.82) < 0.001, "Updated frostedGlass intensity")
    expect(abs(settings.intensity(for: .pureTransparent) - 0.05) < 0.001, "Updated pureTransparent intensity")
    print("PASS: themeIndependentIntensityMemory")

    // 3. AI Tool Integrator (Claude Code, Codex, Cursor, OpenCode, Antigravity)
    let tempHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("deskveil-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempHome) }

    let integrator = AIToolIntegrator(homeDirectory: tempHome, mcpBinaryPath: "/usr/local/bin/deskveil-mcp")

    let claudeURL = integrator.configURL(for: .claudeCode)
    try FileManager.default.createDirectory(at: claudeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #"{"theme":"dark"}"#.write(to: claudeURL, atomically: true, encoding: .utf8)

    expect(integrator.scan(tool: .claudeCode).isDetected, "Claude Code detected")
    expect(!integrator.scan(tool: .claudeCode).isConnected, "Claude Code initially not connected")

    try integrator.setConnected(true, for: .claudeCode)
    expect(integrator.scan(tool: .claudeCode).isConnected, "Claude Code connected after inject")

    let backupDir = tempHome.appendingPathComponent(".deskveil/backups")
    let backups = try FileManager.default.contentsOfDirectory(atPath: backupDir.path)
    expect(!backups.isEmpty, "Backup file should be created before modifying config")

    try integrator.setConnected(false, for: .claudeCode)
    expect(!integrator.scan(tool: .claudeCode).isConnected, "Claude Code disconnected after restore")
    let afterClaude = try String(contentsOf: claudeURL, encoding: .utf8)
    expect(afterClaude.contains("\"theme\""), "Existing Claude config preserved")
    expect(!afterClaude.contains("deskveil-mcp"), "DeskVeil hook removed cleanly")

    for tool: AIToolKind in [.codex, .cursor, .antigravity, .geminiCLI, .openCode, .kimiCode] {
        try integrator.setConnected(true, for: tool)
        expect(integrator.scan(tool: tool).isConnected, "\(tool.rawValue) connected")
        try integrator.setConnected(false, for: tool)
        expect(!integrator.scan(tool: tool).isConnected, "\(tool.rawValue) disconnected")
    }
    print("PASS: aiToolIntegratorAll7Tools")

    // 3b. DSH cordis.patch.yml inject / remove round-trip
    let dshURL = tempHome.appendingPathComponent(".dsh/cordis.patch.yml")
    try FileManager.default.createDirectory(at: dshURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try """
    - config:
        serverName: existing-server
        transport: stdio
        command: /usr/bin/echo
      id: existing-server
      name: '@deepseek-ai/dsh-mcp-client'
    """.write(to: dshURL, atomically: true, encoding: .utf8)

    try integrator.setConnected(true, for: .dsh)
    expect(integrator.scan(tool: .dsh).isConnected, "DSH connected after inject")
    let dshInjected = try String(contentsOf: dshURL, encoding: .utf8)
    expect(dshInjected.contains("- insert:"), "DSH block uses insert form")
    expect(dshInjected.contains("transport: stdio"), "DSH block uses stdio transport")
    expect(dshInjected.contains("existing-server"), "DSH preserves existing patch entries")

    try integrator.setConnected(false, for: .dsh)
    expect(!integrator.scan(tool: .dsh).isConnected, "DSH disconnected after restore")
    let dshAfter = try String(contentsOf: dshURL, encoding: .utf8)
    expect(dshAfter.contains("existing-server"), "DSH existing entries preserved after removal")
    expect(!dshAfter.contains("deskveil-mcp"), "DSH block removed cleanly")
    print("PASS: dshYAMLRoundTrip")

    // 3c. Alma mcp.json inject / remove round-trip (preserves other servers, pins host tool)
    let almaURL = tempHome.appendingPathComponent(".config/alma/mcp.json")
    try FileManager.default.createDirectory(at: almaURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try #"{"mcpServers":{"magpie":{"url":"http://127.0.0.1:3425/mcp"}}}"#
        .write(to: almaURL, atomically: true, encoding: .utf8)
    try integrator.setConnected(true, for: .alma)
    let almaInjected = try String(contentsOf: almaURL, encoding: .utf8)
    expect(almaInjected.contains("\"magpie\""), "Alma config preserves existing servers")
    expect(almaInjected.contains("DESKVEIL_TOOL"), "Alma config pins host tool")
    expect(integrator.scan(tool: .alma).isConnected, "Alma connected after inject")
    try integrator.setConnected(false, for: .alma)
    let almaAfter = try String(contentsOf: almaURL, encoding: .utf8)
    expect(almaAfter.contains("\"magpie\""), "Alma other servers survive removal")
    expect(!almaAfter.contains("deskveil"), "Alma deskveil server removed cleanly")
    print("PASS: almaMcpRoundTrip")

    // 4. LocalStatusServer payload conversion
    let payload = AIStatusPayload(
        sessionId: "sess-1",
        tool: "claude-code",
        title: "Refactor Auth",
        detail: "Waiting approval · Bash",
        state: "waiting_approval"
    )
    let item = payload.toTaskItem()
    expect(item.tool == .claudeCode && item.state == .waitingApproval, "Payload maps to AITaskItem")

    let dshPayload = AIStatusPayload(
        sessionId: "dsh-session",
        tool: "dsh",
        title: "Refactor lock overlay",
        detail: "Running swift build",
        state: "working"
    )
    let dshItem = dshPayload.toTaskItem()
    expect(dshItem.tool == .dsh, "DSH payload resolves to .dsh tool kind")

    let almaPayload = AIStatusPayload(
        sessionId: "alma-thread",
        tool: "alma",
        title: "Alma 任务",
        detail: "正在生成回复",
        state: "working"
    )
    expect(almaPayload.toTaskItem().tool == .alma, "Alma payload resolves to .alma tool kind")
    print("PASS: statusPayloadMapping")

    // 5. Session-title cleaning rejects injected boilerplate, keeps real prompts
    let injected = [
        "# AGENTS.md instructions\n\n<INSTRUCTIONS>\n@/Users/lsm/.codex/RTK.md\n</INSTRUCTIONS>",
        "<USER_REQUEST>\n<external_system_instructions>You are a skill selection assistant.",
        "{\"skillIds\": [], \"reasoning\": \"Continue\"}",
        "Extract memories from this conversation: user: 不对",
    ]
    for text in injected {
        expect(SessionHeuristics.cleanSessionTitle(text) == nil,
               "Injected text is not used as a title: \(text.prefix(24))")
    }
    expect(SessionHeuristics.cleanSessionTitle("重构 OAuth 令牌刷新") == "重构 OAuth 令牌刷新",
           "A real user prompt survives title cleaning")
    expect(SessionHeuristics.cleanSessionTitle("/model") == nil,
           "Slash commands are not used as titles")
    expect(SessionHeuristics.cleanSessionTitle("https://bat.fx.ctripcorp.com/d/PYf6wzpVk") == "bat.fx.ctripcorp.com",
           "A bare URL title degrades to its host instead of a truncated URL")
    print("PASS: sessionTitleCleaning")

    // 6. Codex lifecycle events decide the state instead of file mtime
    let running = [
        "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\"}}",
        "{\"type\":\"response_item\",\"payload\":{\"type\":\"function_call\",\"name\":\"exec_command\"}}",
    ]
    let (runState, runDetail) = SessionHeuristics.inferCodexState(tailLines: running, age: 300)
    expect(runState == .working, "Codex stays working while task_started is the last boundary")
    expect(runDetail.contains("exec_command"), "Codex detail names the running tool")

    let finished = running + ["{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\"}}"]
    let (doneState, _) = SessionHeuristics.inferCodexState(tailLines: finished, age: 5)
    expect(doneState == .completed, "Codex completes on task_complete even if the file is fresh")
    print("PASS: codexLifecycleState")

    // 7. Antigravity reads its own run status, and a stuck run does not claim to be working
    let now = Date()
    let idleRow = SessionHeuristics.AntigravitySummary(
        id: "a", title: "Done task", status: "CASCADE_RUN_STATUS_IDLE",
        notFullyIdle: false, killed: false, lastModified: now
    )
    expect(SessionHeuristics.antigravityState(for: idleRow, now: now).0 == .completed,
           "Antigravity IDLE row reports completed")

    let runningRow = SessionHeuristics.AntigravitySummary(
        id: "b", title: "Active task", status: "CASCADE_RUN_STATUS_RUNNING",
        notFullyIdle: true, killed: false, lastModified: now
    )
    expect(SessionHeuristics.antigravityState(for: runningRow, now: now).0 == .working,
           "Antigravity RUNNING row reports working")

    let stuckRow = SessionHeuristics.AntigravitySummary(
        id: "c", title: "Stuck task", status: "CASCADE_RUN_STATUS_RUNNING",
        notFullyIdle: true, killed: false, lastModified: now.addingTimeInterval(-3600)
    )
    let (stuckState, stuckDetail) = SessionHeuristics.antigravityState(for: stuckRow, now: now)
    expect(stuckState == .completed && stuckDetail.contains("长时间无更新"),
           "A stale Antigravity run degrades to completed instead of hanging on working")
    print("PASS: antigravityRunState")

    // 8. SQLite text dates (`YYYY-MM-DD HH:MM:SS.ffffff+00:00`) parse correctly
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let parsed = SessionHeuristics.parseSQLiteDate("2026-12-10 04:36:15.008988+00:00", parser: parser)
    expect(parsed != nil, "SQLite space-separated date with 6-digit fraction parses")
    print("PASS: sqliteDateParsing")

    // 9. Watch snapshot is capped after merging, so no single agent crowds the others out
    expect(SessionHeuristics.maxWatchedItems >= 6, "Watch cap leaves room for several agents")
    expect(SessionHeuristics.watchPriority(.working) < SessionHeuristics.watchPriority(.completed),
           "Working sessions outrank finished ones when the list is trimmed")
    print("PASS: watchSnapshotCap")

    // 10. Dismissed sessions stay dismissed (and survive a restart via SettingsStore)
    let suiteName = "com.deskveil.selftest.dismissed"
    UserDefaults().removePersistentDomain(forName: suiteName)
    let store = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!)
    expect(store.loadDismissedSessions().isEmpty, "No dismissals before the user clears anything")

    let clearedAt = Date(timeIntervalSince1970: 1_800_000_000)
    store.saveDismissedSessions(["sess-a": clearedAt])
    let reloaded = SettingsStore(defaults: UserDefaults(suiteName: suiteName)!).loadDismissedSessions()
    expect(reloaded["sess-a"] == clearedAt, "A dismissal is persisted across store instances")

    store.saveDismissedSessions([:])
    expect(store.loadDismissedSessions().isEmpty, "Clearing the table removes the stored key")
    UserDefaults().removePersistentDomain(forName: suiteName)
    print("PASS: dismissedSessionPersistence")

    // 11. Claude Code: only top-level assistant/user records count.
    // `api-request-blob` embeds a COPY of an earlier assistant message (tool_use + stop_reason);
    // treating that copy as live made finished sessions show "正在执行" forever.
    let assistantTool = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_A","name":"Bash"}]}}"#
    let userResult = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_A"}]}}"#
    let assistantEnd = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"end_turn","content":[{"type":"text","text":"done"}]}}"#
    // Bookkeeping record that duplicates the old tool_use, as Claude Code really writes it.
    let blob = #"{"type":"api-request-blob","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_OLD","name":"Bash"}]}}"#

    let claudeFinished = SessionHeuristics.claudeTurnState(
        tailLines: [assistantTool, userResult, assistantEnd, blob]
    )
    expect(claudeFinished.pendingTool == nil, "A tool_use copied into api-request-blob is not a live call")
    expect(claudeFinished.endedTurn, "The real end_turn is recognised after bookkeeping records")
    let (claudeDoneState, _) = SessionHeuristics.claudeState(turn: claudeFinished, age: 1500)
    expect(claudeDoneState == .completed, "A finished session is not reported as working")

    let inFlight = SessionHeuristics.claudeTurnState(tailLines: [assistantTool])
    expect(inFlight.pendingTool == "Bash", "A tool_use awaiting its result is a live call")
    let (workState, workDetail) = SessionHeuristics.claudeState(turn: inFlight, age: 90)
    expect(workState == .working && workDetail.contains("Bash"), "An in-flight tool shows the tool name")

    let thinking = SessionHeuristics.claudeTurnState(tailLines: [assistantEnd, #"{"type":"user","message":{"role":"user","content":[{"type":"text","text":"next question"}]}}"#])
    expect(thinking.awaitingAssistant && !thinking.endedTurn,
           "A fresh user prompt reopens the turn")
    print("PASS: claudeTurnParsing")
}

try runTests()
print("ALL SELF-TESTS PASSED")
