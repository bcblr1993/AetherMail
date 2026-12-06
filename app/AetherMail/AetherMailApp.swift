import AppKit
import SwiftUI

@MainActor
final class AetherMailAppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    private var fallbackWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        let silentLaunch = LaunchAtLoginService.wasLaunchedAsLoginItem()
            && controller.launchAtLogin.launchSilentlyAtLogin
            && !CommandLine.arguments.contains("--capture-ui")

        Task { @MainActor [weak self] in
            await self?.controller.bootstrap()
        }

        if silentLaunch {
            NSApp.windows.forEach { $0.orderOut(nil) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 150_000_000)
                NSApp.windows.forEach { window in
                    if window.identifier?.rawValue == "main" || window.title == "AetherMail" {
                        window.orderOut(nil)
                    }
                }
            }
        } else {
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                self?.ensureMainWindowVisible()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !controller.launchAtLogin.keepRunningInMenuBarOnClose
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            ensureMainWindowVisible()
        }
        return true
    }

    func ensureMainWindowVisible() {
        if let existing = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" || $0.title == "AetherMail" }) {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        if let fallbackWindow {
            fallbackWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "AetherMail"
        window.minSize = NSSize(width: 1020, height: 660)
        window.center()
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: RootContentView(controller: controller))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        fallbackWindow = window
    }
}

@main
struct AetherMailApp: App {
    @NSApplicationDelegateAdaptor(AetherMailAppDelegate.self) private var appDelegate

    var body: some Scene {
        Window("AetherMail", id: "main") {
            RootContentView(controller: appDelegate.controller)
        }
        .windowStyle(.titleBar)
        .defaultSize(width: 1240, height: 780)
        .defaultLaunchBehavior(.presented)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    Task { await appDelegate.controller.updater.checkForUpdates(userInitiated: true) }
                }
            }
            CommandMenu("邮箱") {
                Button("写新邮件") {
                    Task {
                        await appDelegate.controller.composeVM.openRestoringDraft(accounts: appDelegate.controller.inboxVM.accounts)
                    }
                }
                .keyboardShortcut("n", modifiers: .command)

                Button("立即同步全部邮箱") {
                    Task { await appDelegate.controller.syncNow() }
                }
                .keyboardShortcut("r", modifiers: [.command, .option])

                Button("添加邮箱账号…") {
                    appDelegate.controller.showAddAccountModal = true
                }
            }
        }

        Settings {
            SettingsView(controller: appDelegate.controller)
        }

        MenuBarExtra("AetherMail", systemImage: "envelope.badge") {
            MenuBarHelperView(controller: appDelegate.controller)
        }
        .menuBarExtraStyle(.window)
    }
}
