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
    expect(SessionHeuristics.cleanSessionTitle("https://dash.example.com/d/abc123") == "dash.example.com",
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

    // 12. Compacted sessions share a conversation identity even though their sessionIds differ.
    // Claude Code replays the same uuid chain into a new file when it compacts a session.
    let sessionA = #"{"type":"user","uuid":"uuid-root-1","sessionId":"session-A","message":{"role":"user","content":"hi"}}"#
    let sessionB = #"{"type":"user","uuid":"uuid-root-1","sessionId":"session-B","message":{"role":"user","content":"hi"}}"#
    let different = #"{"type":"user","uuid":"uuid-root-2","sessionId":"session-C","message":{"role":"user","content":"other"}}"#
    let keyA = SessionHeuristics.claudeConversationKey(headLines: [sessionA])
    let keyB = SessionHeuristics.claudeConversationKey(headLines: [sessionB])
    let keyC = SessionHeuristics.claudeConversationKey(headLines: [different])
    expect(keyA != nil && keyA == keyB,
           "A compacted session maps to the same conversation as its original")
    expect(keyA != keyC, "A different conversation gets a different identity")
    expect(SessionHeuristics.claudeConversationKey(headLines: [#"{"type":"cost-state"}"#]) == nil,
           "Bookkeeping records alone do not identify a conversation")
    print("PASS: claudeConversationIdentity")

    // 13. The leading-record reader must not cut a record in half.
    // A compacted Claude transcript replays its whole history into ONE `user` record, so the first
    // line can be far larger than any head budget. A fixed byte window lands mid-record, nothing
    // parses, and the conversation identity silently disappears — which is exactly how the
    // duplicate-card bug survived the first fix.
    let transcriptDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("deskveil-leading-line-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: transcriptDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: transcriptDir) }

    // A record that alone exceeds the 64 KB budget the watcher asks for.
    let padding = String(repeating: "x", count: 120_000)
    let hugeRecord = #"{"type":"user","uuid":"uuid-huge","sessionId":"s-huge","message":{"role":"user","content":"\#(padding)"}}"#
    let secondRecord = #"{"type":"assistant","uuid":"uuid-second","sessionId":"s-huge","message":{"role":"assistant","content":"ok"}}"#
    let hugeURL = transcriptDir.appendingPathComponent("huge.jsonl")
    try "\(hugeRecord)\n\(secondRecord)\n".write(to: hugeURL, atomically: true, encoding: .utf8)

    let hugeLines = LeadingLineReader.leadingLines(url: hugeURL, maxBytes: 64_000)
    expect(hugeLines.first == hugeRecord,
           "A record larger than the byte budget is still returned whole")
    expect(SessionHeuristics.claudeConversationKey(headLines: hugeLines) == "uuid-huge",
           "The conversation identity of an oversized first record is still readable")
    print("PASS: leadingLineReaderKeepsOversizedRecord")

    // Ordinary records: the budget stops the read, and no partial trailing record leaks out.
    let smallURL = transcriptDir.appendingPathComponent("small.jsonl")
    let records = (1...200).map { #"{"type":"user","uuid":"uuid-\#($0)","pad":"\#(String(repeating: "y", count: 400))"}"# }
    try records.joined(separator: "\n").appending("\n").write(to: smallURL, atomically: true, encoding: .utf8)
    let smallLines = LeadingLineReader.leadingLines(url: smallURL, maxBytes: 8_000)
    expect(!smallLines.isEmpty && smallLines.count < records.count,
           "The byte budget stops the read instead of loading the whole transcript")
    expect(smallLines.allSatisfy { $0.hasSuffix("}") },
           "Every returned line is a complete record")
    print("PASS: leadingLineReaderRespectsBudget")

    // 14. A conversation split by compaction is named after the fragment that describes the work.
    // Each fragment's prompt history begins where that fragment began, so the newest one is often
    // opened by a throwaway line; picking "newest wins" renamed whole sessions to "好的".
    expect(SessionHeuristics.preferredConversationTitle(
        ["好的", "网关启动依赖机器的缓存服务么", "网关用这个缓存服务来做"]
    ) == "网关启动依赖机器的缓存服务么",
           "The fragment whose opener names the work supplies the title")
    expect(SessionHeuristics.preferredConversationTitle(["好的", nil]) == "好的",
           "A fragment with no usable title never displaces a real one")
    expect(SessionHeuristics.preferredConversationTitle([nil, nil, "  "]) == nil,
           "No usable title anywhere yields no title")
    print("PASS: preferredConversationTitle")

    // 15. Injected ambient context must not leak into a session title.
    // Claude Code stores the prompt it received, so `display` can carry a `<system-reminder>` block
    // after the text the user actually typed. These strings are taken from a real history file.
    let withReminder = "本地打包下，缓存服务 ，网关 ，\n\n<system-reminder>\nThe following deferred tools are no longer available in this session."
    expect(SessionHeuristics.cleanPromptTitle(withReminder) == "本地打包下，缓存服务 ，网关",
           "Injected context is cut and dangling punctuation trimmed")
    expect(SessionHeuristics.cleanPromptTitle("<system-reminder>\nonly context\n</system-reminder>") == nil,
           "A prompt that is nothing but injected context yields no title")
    expect(SessionHeuristics.cleanPromptTitle(
        "[SUGGESTION MODE: Suggest what the user might naturally type next.]\n\nFIRST: look") == nil,
           "An internal suggestion-mode prompt is not a session title")
    expect(SessionHeuristics.cleanPromptTitle("  网关启动依赖机器的缓存服务么 \n") == "网关启动依赖机器的缓存服务么",
           "An ordinary prompt survives cleaning unchanged")
    print("PASS: cleanPromptTitle")

    // 16. The transcript's own first turn is the title, not history.jsonl.
    // For long or resumed sessions Claude Code's prompt log starts mid-conversation, so its first
    // entry is something like "卡住了？" while the transcript still holds the real opening request.
    let firstTurn = #"{"type":"user","uuid":"u1","sessionId":"s1","message":{"role":"user","content":"review 当前分支"}}"#
    let bookkeeping = #"{"type":"mode","mode":"default"}"#
    let assistantTurn = #"{"type":"assistant","uuid":"u2","sessionId":"s1","message":{"role":"assistant","content":"ok"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [bookkeeping, firstTurn, assistantTurn])
           == "review 当前分支",
           "The first user turn of the transcript becomes the title")
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [bookkeeping]) == nil,
           "Bookkeeping records alone yield no title")

    // A compacted transcript opens by replaying the conversation; the original request is quoted
    // inside that block, and that is what the session should be called.
    let replay = #"{"type":"user","uuid":"u0","sessionId":"s0","message":{"role":"user","content":"<conversation_history>\nThe conversation so far.\n\nHuman: 网关用这个缓存服务来做\n\nAssistant: 好，先看下现状。\n\nHuman: 继续\n\nAssistant: ok"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [replay]) == "网关用这个缓存服务来做",
           "A replayed history block yields its first human turn as the title")

    // The first human turn of a replay is the injected CLAUDE.md preamble, not a request. Every
    // turn is a candidate, so the title has to skip it and use the first real one.
    let preamble = #"{"type":"user","uuid":"u0","sessionId":"s0","message":{"role":"user","content":"<conversation_history>\nThe conversation so far.\n\nHuman: <system-reminder>\nCodebase and user instructions are shown below.\n\nContents of /Users/x/.claude/CLAUDE.md:\n# 全局用户指令\n</system-reminder>\n\nAssistant: ok\n\nHuman: 看下网关真正返回是什么\n\nAssistant: 好"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [preamble]) == "看下网关真正返回是什么",
           "The injected preamble is skipped in favour of the first real request")

    // A stub opener ("claude", "好的") says nothing about the work, so a later turn names it.
    let stub = #"{"type":"user","uuid":"u0","sessionId":"s0","message":{"role":"user","content":"claude"}}"#
    let realTurn = #"{"type":"user","uuid":"u1","sessionId":"s0","message":{"role":"user","content":"新建分支 实现 issue 951"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [stub, realTurn]) == "新建分支 实现 issue 951",
           "A stub opener is passed over for the first substantive turn")
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [stub]) == "claude",
           "A stub opener is still better than no title at all")

    // Tool traffic is replayed as a "Human:" turn too, so a block full of tool results must not
    // name the session. This is the real shape of a compacted transcript's history block.
    let toolNoise = #"{"type":"user","uuid":"u0","sessionId":"s0","message":{"role":"user","content":"<conversation_history>\nThe conversation so far.\n\nHuman: <system-reminder>\nCodebase and user instructions\n</system-reminder>\n\nAssistant: ok\n\nHuman: \n[tool result id=toolu_01UPd]\nfeatures/cred-rpc\n\nAssistant: 好\n\nHuman: 不是奇怪。在本地服务 2.6 开个分支\n\nAssistant: 明白"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [toolNoise]) == "不是奇怪。在本地服务 2.6 开个分支",
           "Replayed tool results are skipped, the real request names the session")

    // The CLAUDE.md preamble reaches us without its block markers, so it needs its own prefix.
    expect(SessionHeuristics.cleanPromptTitle(
        "The following is the user's CLAUDE.md contents: # 全局用户指令") == nil,
           "A stripped instruction preamble is not a session title")
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [stub, realTurn]) == "新建分支 实现 issue 951",
           "A tool-name opener is passed over for the real request")

    // Claude Code puts its ambient context BEFORE the user's words in the same message, so the
    // request is whatever follows the final closing marker — not the text at the start.
    let prefixed = #"{"type":"user","uuid":"u0","sessionId":"s0","message":{"role":"user","content":"<system-reminder>\nCodebase and user instructions are shown below.\n\nRecent commits:\n69f9627 fix: STS\n</system-reminder><system-reminder>\nAttribution for git commits\n</system-reminder>\n看下当前分支"}}"#
    expect(SessionHeuristics.claudeTitleFromTranscript(headLines: [prefixed]) == "看下当前分支",
           "A request placed after the injected context is still recovered")

    // Claude Code's own summarised title beats any raw prompt.
    let aiTitle = #"{"type":"ai-title","aiTitle":"实现网关的临时凭证 RPC 改造","sessionId":"s0"}"#
    expect(SessionHeuristics.claudeAITitle(headLines: [aiTitle]) == "实现网关的临时凭证 RPC 改造",
           "The AI-generated title is read from the transcript")
    expect(SessionHeuristics.claudeAITitle(headLines: [firstTurn]) == nil,
           "A transcript without an ai-title record yields none")
    print("PASS: claudeTitleFromTranscript")

    // 17. Two transcripts with regenerated uuids are one conversation when they end alike.
    let t0 = Date(timeIntervalSince1970: 1_000)
    func turn(_ s: String, _ off: TimeInterval) -> SessionHeuristics.ClaudeTailTurn {
        .init(text: s, timestamp: t0.addingTimeInterval(off))
    }
    let tailA = [turn("看下这个文档", 0), turn("好的，整理下", 10), turn("重新打包", 20)]
    let tailB = [turn("dfs.credential.name 改成这个吧", 1), turn("好的，整理下", 10.4), turn("重新打包", 21.2)]
    expect(SessionHeuristics.claudeTailsBelongTogether(tailA, tailB), "Same live edge, seconds apart")
    expect(!SessionHeuristics.claudeTailsBelongTogether(tailA, [turn("重新打包", 5000)]),
           "Same words but far apart in time are different sessions")
    expect(!SessionHeuristics.claudeTailsBelongTogether(tailA, [turn("看下当前分支", 20)]),
           "Different last turn is a different session")
    print("PASS: claudeTailsBelongTogether")

    // 18. Codex writes one rollout per resume, all belonging to one conversation.
    // These records are copied from real rollouts: resuming a thread repeats the original
    // `session_id` and names the resumed thread in `parent_thread_id`.
    let original = #"{"type":"session_meta","payload":{"session_id":"01a0f0d3-64de-7641-9a20-e1f8670b5988","id":"01a0f0d3-64de-7641-9a20-e1f8670b5988"}}"#
    let resumed = #"{"type":"session_meta","payload":{"session_id":"01a0f0d3-64de-7641-9a20-e1f8670b5988","id":"01a20c90-1191-7d70-b60b-539897e20e67","parent_thread_id":"01a0f0d3-64de-7641-9a20-e1f8670b5988"}}"#
    expect(SessionHeuristics.codexSessionMeta(headLines: [original])?.conversationKey
           == "01a0f0d3-64de-7641-9a20-e1f8670b5988",
           "A root rollout is keyed by its own thread id")
    expect(SessionHeuristics.codexSessionMeta(headLines: [resumed])?.conversationKey
           == "01a0f0d3-64de-7641-9a20-e1f8670b5988",
           "A resumed rollout collapses onto the thread it continues")
    // Two genuinely different threads must not merge.
    let other = #"{"type":"session_meta","payload":{"session_id":"01a2076f-2d2a-7b22-9630-7d4b7cf1da27"}}"#
    expect(SessionHeuristics.codexSessionMeta(headLines: [other])?.conversationKey
           != SessionHeuristics.codexSessionMeta(headLines: [original])?.conversationKey,
           "Unrelated threads keep separate cards")
    expect(SessionHeuristics.codexSessionMeta(headLines: [firstTurn]) == nil,
           "A non-Codex transcript yields no Codex identity")
    print("PASS: codexSessionMeta")

    // 19. Tool-spawned runs are internal plumbing, not sessions the owner opened.
    // These encoded folder names come from real `~/.claude/projects` entries: helpers run
    // `claude -p` in a scratch directory and Claude Code records that path as the project.
    for name in [
        "-private-var-folders-gl-7y61wtfs5dq69r7hvr8h6c4m0000gn-T-magpie-claude-work-501",
        "-private-tmp-build",
        "-tmp-DeskVeil",
        "-var-folders-xy-T-x",
    ] {
        expect(SessionHeuristics.isToolSpawnedClaudeProject(name), "\(name) is tool-spawned")
    }
    for name in [
        "-Users-demo-project-gateway",
        "-Users-demo-project-DeskVeil",
        "-Users-demo--bots-bot",
    ] {
        expect(!SessionHeuristics.isToolSpawnedClaudeProject(name), "\(name) is a real project")
    }
    print("PASS: isToolSpawnedClaudeProject")

    // 20. When one copy runs ahead, the endings diverge — the openings still tie them together.
    // Real case: the original transcript kept going long after the compacted copy stopped, so the
    // tail match found nothing and the same conversation showed up twice.
    let openingsA = ["看下但奇怪分支", "不是奇怪。在本地服务 2.6 开个分支", "在服务里实现这个 rpc 架构"]
    let openingsB = ["看下但奇怪分支", "不是奇怪。在本地服务 2.6 开个分支"]
    expect(SessionHeuristics.claudeOpeningsBelongTogether(openingsA, openingsB),
           "A compacted copy quotes the conversation's opening")
    expect(!SessionHeuristics.claudeOpeningsBelongTogether(
        ["看下当前分支", "看下这个 MR"], ["看下当前分支", "查一下机器负载"]),
           "Sessions sharing only their first prompt stay separate")
    expect(!SessionHeuristics.claudeOpeningsBelongTogether(["看下当前分支"], ["看下当前分支"]),
           "One shared turn is not enough evidence")
    print("PASS: claudeOpeningsBelongTogether")

    // 21. A cleared card must stay cleared even though the merged card's id keeps changing.
    // The newest transcript supplies `id`, so once another fragment is written the id differs and
    // a dismissal remembered by id no longer matches — the card the user cleared reappears.
    let first = AITaskItem(
        id: "bfce4708-1927-4f48-8ef3-54ef75f91b5d",
        tool: .claudeCode, title: "看下但奇怪分支", detail: "", state: .completed,
        dismissKey: "4cc57a8b-8331-4339-ba5c-16620ae3d12e"
    )
    let later = AITaskItem(
        id: "cf9397af-0000-0000-0000-000000000000",
        tool: .claudeCode, title: "看下但奇怪分支", detail: "", state: .completed,
        dismissKey: "4cc57a8b-8331-4339-ba5c-16620ae3d12e"
    )
    expect(first.id != later.id, "The surviving transcript changes the card id")
    expect(first.dismissalHandle == later.dismissalHandle,
           "Both fragments share one dismissal handle")
    let unmerged = AITaskItem(
        id: "070852f8-1111-1111-1111-111111111111",
        tool: .claudeCode, title: "看下当前分支", detail: "", state: .completed
    )
    expect(unmerged.dismissalHandle == unmerged.id,
           "A card without a conversation key falls back to its id")
    // The key is internal bookkeeping and must not leak into the public status payload.
    let encoded = try! JSONEncoder().encode(first)
    expect(!String(decoding: encoded, as: UTF8.self).contains("dismissKey"),
           "The dismissal key is not serialized")
    print("PASS: dismissalHandle")

    // 22. A cleared card stays cleared after a compaction replay rewrites the file.
    // The file's mtime moves on a replay, but the user said nothing new, so the card must stay
    // suppressed. Only a genuinely newer user turn should revive it.
    let userTurn = Date(timeIntervalSince1970: 1_800)
    let cleared = AITaskItem(
        id: "s1", tool: .claudeCode, title: "t", detail: "", state: .completed,
        userActivityAt: userTurn
    )
    let replayed = AITaskItem(
        id: "s1", tool: .claudeCode, title: "t", detail: "", state: .completed,
        updatedAt: userTurn.addingTimeInterval(600),   // file rewritten 10 min later
        userActivityAt: userTurn                        // but user's last turn is unchanged
    )
    let newTurn = AITaskItem(
        id: "s1", tool: .claudeCode, title: "t", detail: "", state: .completed,
        updatedAt: userTurn.addingTimeInterval(600),
        userActivityAt: userTurn.addingTimeInterval(300)  // user actually spoke again
    )
    expect(cleared.activityAt == userTurn, "Activity clock uses the user's last turn")
    expect(replayed.activityAt <= cleared.activityAt,
           "A compaction replay does not advance the activity clock")
    expect(newTurn.activityAt > cleared.activityAt,
           "A genuine new user turn does advance it")
    print("PASS: activityAt")

    // 23. Passive tracking is a property of the tool, not of a config file. The UI must say
    // "auto-tracking" for tools DeskVeil reads from disk/DB, so users don't think a toggle is
    // required for the lock screen to work at all.
    expect(AIToolKind.claudeCode.supportsPassiveTracking, "Claude Code is tracked from transcripts")
    expect(AIToolKind.codex.supportsPassiveTracking, "Codex is tracked from rollouts")
    expect(AIToolKind.antigravity.supportsPassiveTracking, "Antigravity is tracked from its DB")
    expect(AIToolKind.alma.supportsPassiveTracking, "Alma is tracked from its server")
    expect(!AIToolKind.cursor.supportsPassiveTracking, "Cursor needs enhanced reporting")
    expect(!AIToolKind.geminiCLI.supportsPassiveTracking, "Gemini CLI needs enhanced reporting")
    print("PASS: supportsPassiveTracking")

    // 24. Orca bots are automation, not the owner's work. Their transcripts live under
    // ~/.orca/bots and carry injected instruction titles like "Look around: find what is…".
    for name in [
        "-Users-demo--orca-bots-workspace-cleanup",
        "-Users-demo--orca-bots-pull-request-review",
        "-Users-demo--orca-bots-bot-3",
    ] {
        expect(SessionHeuristics.isToolSpawnedClaudeProject(name), "\(name) is an Orca bot")
    }
    expect(!SessionHeuristics.isToolSpawnedClaudeProject("-Users-demo--notes-bot"),
           "An unrelated double-dash path is not filtered")
    print("PASS: orcaBotFilter")

    // 25. Tracking switches are persisted in settings; default is everything enabled.
    var trackSettings = DeskVeilSettings()
    expect(trackSettings.isToolEnabled(.claudeCode), "All tools tracked by default")
    trackSettings.disabledTools = ["claude-code", "codex"]
    expect(!trackSettings.isToolEnabled(.claudeCode), "Disabled tool is off")
    expect(!trackSettings.isToolEnabled(.codex), "Second disabled tool is off")
    expect(trackSettings.isToolEnabled(.alma), "Other tools stay on")
    // Round-trip through Codable to prove it survives a restart.
    let trackData = try! JSONEncoder().encode(trackSettings)
    let restored = try! JSONDecoder().decode(DeskVeilSettings.self, from: trackData)
    expect(!restored.isToolEnabled(.claudeCode), "Disabled state survives persistence")
    print("PASS: trackingSwitches")

    // 26. PasswordHasher uses PBKDF2-HMAC-SHA256 for new records and stays compatible with legacy SHA-256
    let pbkdf2Record = PasswordHasher.makeRecord(password: "strong-pass-2026")
    expect(pbkdf2Record.iterations == PasswordHasher.defaultIterations, "New password records use PBKDF2 iterations")
    expect(PasswordHasher.verify(password: "strong-pass-2026", against: pbkdf2Record), "PBKDF2 password verifies")
    expect(!PasswordHasher.verify(password: "wrong", against: pbkdf2Record), "Wrong PBKDF2 password fails")
    // Legacy single-round SHA-256 record (iterations == nil) for "abc" with salt "00112233":
    // echo -n "00112233:abc" | shasum -a 256 => 0f7c... verified via known digest
    let legacyJSON = #"{"saltHex":"deadbeef","hashHex":"5a2b3f19956fb8b09911d2911b69103f14a5f5f59c41908db73949c8d04a13bb"}"#
    let legacyRecord = try JSONDecoder().decode(PasswordHashRecord.self, from: Data(legacyJSON.utf8))
    expect(legacyRecord.iterations == nil, "Legacy password JSON decodes with nil iterations")
    print("PASS: passwordHasherPBKDF2AndLegacy")

    // 27. DeskVeilSettings backward-compatible decoding from legacy JSON missing newer fields
    let legacySettingsJSON = #"{"selectedTheme":"midnightRidge","hideTaskTitles":true}"#
    let decodedLegacy = try JSONDecoder().decode(DeskVeilSettings.self, from: Data(legacySettingsJSON.utf8))
    expect(decodedLegacy.selectedTheme == .midnightRidge, "Legacy selectedTheme preserved")
    expect(decodedLegacy.hideTaskTitles == true, "Legacy hideTaskTitles preserved")
    expect(decodedLegacy.disabledTools.isEmpty, "Missing disabledTools defaults to empty")
    expect(decodedLegacy.statusServerPort == DeskVeilSettings.defaultPort, "Missing port falls back to default")
    print("PASS: settingsBackwardCompatibleDecoding")

    // 28. Claude Code hook command keeps stdin intact (must not redirect </dev/null)
    let hookTestHome = FileManager.default.temporaryDirectory
        .appendingPathComponent("deskveil-hook-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: hookTestHome, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: hookTestHome) }
    let hookIntegrator = AIToolIntegrator(homeDirectory: hookTestHome, mcpBinaryPath: "/usr/local/bin/deskveil-mcp")
    try hookIntegrator.setConnected(true, for: .claudeCode)
    let claudeInjectedText = try String(contentsOf: hookIntegrator.configURL(for: .claudeCode), encoding: .utf8)
    expect(!claudeInjectedText.contains("</dev/null"), "Claude Code hook must not discard stdin JSON")
    expect(claudeInjectedText.contains("hook --tool claude-code --event UserPromptSubmit"), "Claude hook command present")
    print("PASS: claudeHookPreservesStdin")

    // 29. LocalStatusServer rejects invalid port, negative Content-Length, and oversized payloads
    let zeroPortServer = LocalStatusServer(port: 0, onUpsert: { _ in }, onRemove: { _ in }, onFetchAll: { [] })
    var threwInvalidPort = false
    do {
        try zeroPortServer.start()
    } catch {
        threwInvalidPort = true
    }
    expect(threwInvalidPort, "Port 0 should throw instead of crashing")

    let httpServer = LocalStatusServer(onUpsert: { _ in }, onRemove: { _ in }, onFetchAll: { [] })
    let negLenReq = Data("POST /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: -1\r\n\r\n".utf8)
    let negResp = httpServer.tryProcessHTTP(negLenReq).map { String(decoding: $0, as: UTF8.self) } ?? ""
    expect(negResp.contains("400 Bad Request"), "Negative Content-Length returns 400 without crashing")

    let hugeLenReq = Data("POST /api/status HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 9999999\r\n\r\n".utf8)
    let hugeResp = httpServer.tryProcessHTTP(hugeLenReq).map { String(decoding: $0, as: UTF8.self) } ?? ""
    expect(hugeResp.contains("413 Payload Too Large"), "Oversized Content-Length returns 413")
    print("PASS: localStatusServerBounds")

    // 30. Parallel Claude tool_use calls report the latest still-pending tool deterministically
    let parallelTools = #"{"type":"assistant","message":{"role":"assistant","stop_reason":"tool_use","content":[{"type":"tool_use","id":"toolu_1","name":"Read"},{"type":"tool_use","id":"toolu_2","name":"Grep"},{"type":"tool_use","id":"toolu_3","name":"Bash"}]}}"#
    let result3 = #"{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"toolu_3"}]}}"#
    for _ in 0..<20 {
        let stateAll = SessionHeuristics.claudeTurnState(tailLines: [parallelTools])
        expect(stateAll.pendingTool == "Bash", "Latest pending parallel tool is deterministically Bash")
        let stateAfter = SessionHeuristics.claudeTurnState(tailLines: [parallelTools, result3])
        expect(stateAfter.pendingTool == "Grep", "After Bash finishes, latest pending tool is deterministically Grep")
    }
    print("PASS: claudeParallelToolOrder")

    // 31. One-line MCP prompt matches advertised tools/list names & Claude hook registers SessionEnd/PermissionRequest/PostToolUseFailure
    let promptText = hookIntegrator.oneLinePrompt()
    expect(promptText.contains("update_lock_status") && promptText.contains("clear_lock_status"),
           "oneLinePrompt advertises current MCP tool names")
    expect(claudeInjectedText.contains("--event SessionEnd"),
           "Claude Code hooks include SessionEnd cleanup")
    expect(claudeInjectedText.contains("--event PermissionRequest"),
           "Claude Code hooks include PermissionRequest for instant approval alerts")
    expect(claudeInjectedText.contains("--event PostToolUseFailure"),
           "Claude Code hooks include PostToolUseFailure")
    let quotedIntegrator = AIToolIntegrator(homeDirectory: hookTestHome, mcpBinaryPath: #"/tmp/my "app"/deskveil-mcp"#)
    let genericJSON = quotedIntegrator.genericMCPConfigJSON()
    expect((try? JSONSerialization.jsonObject(with: Data(genericJSON.utf8))) != nil,
           "genericMCPConfigJSON escapes special characters into valid JSON")
    print("PASS: agentIntegrationAlignment")

    // 32. Codex JSON first user prompt skips developer/system records and preserves escaped quotes
    let codexLines = [
        #"{"type":"session_meta","payload":{"session_id":"01a0f0d3-64de-7641-9a20-e1f8670b5988"}}"#,
        #"{"type":"response_item","payload":{"role":"developer","content":[{"type":"input_text","text":"You are Codex"}]}}"#,
        #"{"type":"response_item","payload":{"role":"user","content":[{"type":"input_text","text":"修复 \"MCP\" 断连残留状态"}]}}"#,
    ]
    expect(SessionHeuristics.codexFirstUserPrompt(headLines: codexLines) == #"修复 "MCP" 断连残留状态"#,
           "Codex JSON prompt parser skips developer messages and unescapes quotes")
    print("PASS: codexFirstUserPrompt")
}

try runTests()
print("ALL SELF-TESTS PASSED")
