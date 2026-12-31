import AppKit
import DeskVeilCore
import SwiftUI

@main
struct DeskVeilApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        MenuBarExtra {
            MenuBarContentView(appState: appState)
        } label: {
            HStack(spacing: 4) {
                if appState.waitingApprovalCount > 0 {
                    Image(systemName: "lock.trianglebadge.exclamationmark.fill")
                    Text("\(appState.waitingApprovalCount)")
                        .font(.caption2.bold())
                        .monospacedDigit()
                } else if appState.errorCount > 0 {
                    Image(systemName: "exclamationmark.shield.fill")
                    Text("\(appState.errorCount)")
                        .font(.caption2.bold())
                        .monospacedDigit()
                } else {
                    Image(systemName: "lock.shield.fill")
                }
            }
        }

        Window("栖幕 DeskVeil", id: "settings") {
            SettingsView(appState: appState)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 960, height: 650)
        .windowResizability(.contentMinSize)
    }
}

private struct MenuBarContentView: View {
    @ObservedObject var appState: AppState
    @Environment(\.openWindow) private var openWindow

    private var aiSummaryText: String {
        var parts: [String] = []
        if appState.waitingApprovalCount > 0 { parts.append("\(appState.waitingApprovalCount) 待审批") }
        if appState.workingCount > 0 { parts.append("\(appState.workingCount) 执行中") }
        if appState.errorCount > 0 { parts.append("\(appState.errorCount) 异常") }
        if appState.completedCount > 0 { parts.append("\(appState.completedCount) 已完成") }
        if parts.isEmpty { return "\(appState.tasks.count) 项" }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button {
            appState.lock()
        } label: {
            Label(
                "立即锁屏 (\(GlobalHotkeyManager.describeHotkey(keyCode: appState.settings.hotkeyKeyCode, modifiers: appState.settings.hotkeyModifiers)))",
                systemImage: "lock.fill"
            )
        }

        Divider()

        if appState.tasks.isEmpty {
            Text("AI 任务：当前空闲")
        } else {
            Menu("AI 任务：\(aiSummaryText)") {
                ForEach(appState.tasks.prefix(8)) { task in
                    Button {
                        appState.removeTask(id: task.id)
                    } label: {
                        let prefix = stateBadgeText(task.state)
                        let detail = task.detail.isEmpty ? "" : " — \(task.detail)"
                        Text("\(prefix) [\(task.tool.displayName)] \(task.title)\(detail)")
                    }
                }
                if appState.tasks.count > 8 {
                    Divider()
                    Text("还有 \(appState.tasks.count - 8) 项，请在控制台查看")
                }
                Divider()
                Text("点击任意任务可从锁屏忽略")
                if appState.clearableCompletedCount > 0 {
                    Button("清除已完成 (\(appState.clearableCompletedCount))") {
                        appState.clearCompletedTasks()
                    }
                }
            }
        }

        Divider()

        Menu("锁屏外观：\(appState.settings.selectedTheme.displayName)") {
            ForEach(LockTheme.allCases) { theme in
                Button {
                    appState.settings.selectedTheme = theme
                } label: {
                    if appState.settings.selectedTheme == theme {
                        Label(theme.displayName, systemImage: "checkmark")
                    } else {
                        Text(theme.displayName)
                    }
                }
            }
        }

        Toggle("隐私模式（隐藏任务标题）", isOn: $appState.settings.hideTaskTitles)
        Toggle("保后台防休眠", isOn: $appState.settings.keepSystemAwake)
        Toggle("保持屏幕常亮", isOn: $appState.settings.keepDisplayOn)
            .disabled(!appState.settings.keepSystemAwake)

        Divider()

        Button("注入 AI 演示任务") {
            appState.loadDemoTasks()
        }

        Button("打开控制台与设置...") {
            NSApp.activate(ignoringOtherApps: true)
            openWindow(id: "settings")
        }

        Divider()

        Button("退出 栖幕 DeskVeil") {
            appState.flushPendingSettingsSave()
            appState.wakeController.release()
            appState.inputInterceptor.stop()
            NSApp.terminate(nil)
        }
    }

    private func stateBadgeText(_ state: AITaskState) -> String {
        switch state {
        case .waitingApproval: return "🟠"
        case .working: return "🔵"
        case .error: return "🔴"
        case .completed: return "🟢"
        case .idle: return "⚪️"
        }
    }
}
