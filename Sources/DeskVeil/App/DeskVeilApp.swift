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
                Image(systemName: appState.waitingApprovalCount > 0 ? "lock.trianglebadge.exclamationmark.fill" : "lock.shield.fill")
                if appState.waitingApprovalCount > 0 {
                    Text("\(appState.waitingApprovalCount)")
                        .font(.caption2.bold())
                        .monospacedDigit()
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
}
