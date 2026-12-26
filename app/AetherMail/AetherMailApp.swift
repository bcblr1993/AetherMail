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

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        ensureMainWindowVisible()
        Task { @MainActor in
            await controller.handleIncomingURL(url)
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let composeItem = NSMenuItem(title: "写新邮件", action: #selector(dockComposeAction), keyEquivalent: "")
        composeItem.target = self
        menu.addItem(composeItem)

        let syncItem = NSMenuItem(title: "立即同步全部邮箱", action: #selector(dockSyncAction), keyEquivalent: "")
        syncItem.target = self
        menu.addItem(syncItem)

        let searchItem = NSMenuItem(title: "极速全文搜索…", action: #selector(dockSearchAction), keyEquivalent: "")
        searchItem.target = self
        menu.addItem(searchItem)

        menu.addItem(.separator())

        let dndItem = NSMenuItem(title: "临时免打扰", action: #selector(dockToggleDndAction), keyEquivalent: "")
        dndItem.target = self
        dndItem.state = controller.pushPrefs.manualTemporaryDND ? .on : .off
        menu.addItem(dndItem)
        return menu
    }

    @objc private func dockComposeAction() {
        ensureMainWindowVisible()
        Task { @MainActor in
            await controller.composeVM.openRestoringDraft(accounts: controller.inboxVM.accounts)
        }
    }

    @objc private func dockSyncAction() {
        Task { @MainActor in
            await controller.syncNow()
        }
    }

    @objc private func dockSearchAction() {
        ensureMainWindowVisible()
        controller.searchVM.open()
    }

    @objc private func dockToggleDndAction() {
        controller.pushPrefs.manualTemporaryDND.toggle()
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

                Divider()

                Button("极速全文搜索…") {
                    appDelegate.controller.searchVM.open()
                }
                .keyboardShortcut("k", modifiers: .command)

                Button("在当前邮件正文中查找") {
                    if appDelegate.controller.inboxVM.selectedMessageDetail != nil {
                        appDelegate.controller.showInMailFindBar = true
                    }
                }
                .keyboardShortcut("f", modifiers: .command)

                Divider()

                Button("立即加密同步配置到 iCloud") {
                    _ = appDelegate.controller.backupConfigToICloud()
                }

                Button("键盘快捷键指南") {
                    appDelegate.controller.showShortcutsModal = true
                }
                .keyboardShortcut("/", modifiers: .command)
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
