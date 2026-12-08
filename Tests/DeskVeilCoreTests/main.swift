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
    print("PASS: statusPayloadMapping")
}

try runTests()
print("ALL SELF-TESTS PASSED")
