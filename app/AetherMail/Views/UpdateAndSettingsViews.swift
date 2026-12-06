import SwiftUI

struct UpdateModalView: View {
    @Bindable var updater: AppUpdaterService

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.accentColor)
                            .frame(width: 36, height: 36)
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.title3)
                            .foregroundStyle(.white)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("应用内在线更新")
                            .font(.headline)
                        Text("当前版本 v\(updater.currentVersion) (Build \(updater.currentBuild)) · Apple Silicon")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button("✕") { updater.isPresented = false }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            Divider()

            stateBody

            Divider()

            HStack {
                Toggle("启动时自动检查更新", isOn: $updater.autoCheckOnLaunch)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                actionButtons
            }
        }
        .padding(20)
        .frame(width: 500)
    }

    @ViewBuilder
    private var stateBody: some View {
        switch updater.state {
        case .idle:
            VStack(alignment: .leading, spacing: 6) {
                Text("通过 GitHub Releases 在线检查并验证 SHA-256 与代码签名后自动替换升级。")
                    .font(.callout)
                Text("更新源：\(updater.feedURLString)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

        case .checking:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在连接 GitHub Releases 检查最新版本…")
                    .font(.callout)
            }
            .padding(.vertical, 8)

        case let .upToDate(ver):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已是最新版本（v\(ver)）")
                        .font(.callout.weight(.semibold))
                    if let checked = updater.lastCheckedAt {
                        Text("上次检查：\(checked.formatted(date: .omitted, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)

        case let .available(manifest):
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("发现新版本 v\(manifest.version)")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    if let size = manifest.sizeBytes {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption.monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                }
                ScrollView {
                    Text(manifest.notesMarkdown.isEmpty ? "包含性能优化与功能修复。" : manifest.notesMarkdown)
                        .font(.caption)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(10)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))

                Text("SHA-256：\(manifest.sha256)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

        case let .downloading(progress):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("正在在线下载更新包…")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                }
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
            .padding(.vertical, 8)

        case .verifying:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在校验 SHA-256 摘要与 Apple Developer ID 代码签名…")
                    .font(.callout)
            }
            .padding(.vertical, 8)

        case let .readyToInstall(manifest, _):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text("v\(manifest.version) 校验通过，准备替换应用并重启。")
                    .font(.callout)
            }

        case .installing:
            HStack(spacing: 10) {
                ProgressView()
                Text("正在完成更新安装并重启 AetherMail…")
                    .font(.callout)
            }
            .padding(.vertical, 8)

        case let .failed(message):
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .textSelection(.enabled)
            }
            .padding(10)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    @ViewBuilder
    private var actionButtons: some View {
        switch updater.state {
        case .checking, .downloading:
            Button("取消") { updater.cancelUpdate() }
                .buttonStyle(.bordered)
            Button("后台继续") { updater.isPresented = false }
                .buttonStyle(.bordered)
        case .verifying, .installing:
            Button("后台继续") { updater.isPresented = false }
                .buttonStyle(.bordered)
        case .available:
            Button("稍后") { updater.isPresented = false }
                .buttonStyle(.bordered)
            Button("下载并安装更新") {
                Task { await updater.downloadAndInstallUpdate() }
            }
            .buttonStyle(.borderedProminent)
        case .readyToInstall:
            Button("稍后") { updater.isPresented = false }
                .buttonStyle(.bordered)
            Button("立即安装并重启") {
                Task { await updater.downloadAndInstallUpdate() }
            }
            .buttonStyle(.borderedProminent)
        case .failed:
            Button("关闭") { updater.isPresented = false }
                .buttonStyle(.bordered)
            if updater.lastAvailableManifest != nil {
                Button("重试下载") {
                    Task { await updater.downloadAndInstallUpdate() }
                }
                .buttonStyle(.bordered)
            }
            Button("重新检查") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
        default:
            Button("关闭") { updater.isPresented = false }
                .buttonStyle(.bordered)
            Button(updater.isOperationActive ? "更新进行中…" : "立即检查更新") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(updater.isOperationActive)
        }
    }
}

struct SettingsView: View {
    @Bindable var controller: AppController
    @State private var accountPendingRename: AccountConfig?
    @State private var renameDraft = ""
    @State private var accountPendingDelete: AccountConfig?
    @State private var notificationsEnabled: Bool = NotificationService.shared.notificationsEnabled

    var body: some View {
        Form {
            Section("启动与后台常驻") {
                HStack {
                    Toggle("开机自动启动 AetherMail", isOn: Binding(
                        get: { controller.launchAtLogin.isEnabled },
                        set: { newValue in
                            controller.launchAtLogin.setEnabled(newValue)
                        }
                    ))
                    Spacer()
                    Text(controller.launchAtLogin.status.descriptionText)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (controller.launchAtLogin.status == .enabled ? Color.green : Color.secondary).opacity(0.14),
                            in: Capsule()
                        )
                        .foregroundStyle(controller.launchAtLogin.status == .enabled ? .green : .secondary)
                }

                if controller.launchAtLogin.status == .requiresApproval {
                    HStack {
                        Text("系统要求你在登录项中手动确认开启")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("打开系统登录项设置") {
                            controller.launchAtLogin.openSystemSettings()
                        }
                        .controlSize(.small)
                    }
                }

                if let err = controller.launchAtLogin.lastErrorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }

                Toggle(isOn: Binding(
                    get: { controller.launchAtLogin.launchSilentlyAtLogin },
                    set: { controller.launchAtLogin.launchSilentlyAtLogin = $0 }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("开机时静默启动到菜单栏")
                        Text("不弹出主窗口，后台低耗静默收信")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle("关闭主窗口时保持后台常驻", isOn: Binding(
                    get: { controller.launchAtLogin.keepRunningInMenuBarOnClose },
                    set: { controller.launchAtLogin.keepRunningInMenuBarOnClose = $0 }
                ))
            }

            Section("自动同步与定时收信") {
                Toggle("新邮件与验证码桌面通知", isOn: $notificationsEnabled)
                    .onChange(of: notificationsEnabled) { _, newValue in
                        NotificationService.shared.notificationsEnabled = newValue
                    }
                Toggle("启用 IMAP IDLE 实时秒级收信", isOn: $controller.idlePushEnabled)
                    .onChange(of: controller.idlePushEnabled) { _, _ in
                        Task { await controller.startIdleWatchersIfEnabled() }
                    }
                Picker("历史邮件本地缓存范围", selection: $controller.historySyncDays) {
                    Text("最近 30 天").tag(30)
                    Text("最近 1 年（推荐）").tag(365)
                    Text("全部历史邮件").tag(0)
                }
                .onChange(of: controller.historySyncDays) { _, _ in
                    controller.startBackgroundBackfillLoop(forceRestart: true)
                }
                Picker("后台定时收信频率", selection: $controller.syncIntervalSeconds) {
                    Text("每 1 分钟").tag(60)
                    Text("每 3 分钟（推荐）").tag(180)
                    Text("每 5 分钟").tag(300)
                    Text("每 15 分钟").tag(900)
                    Text("每 30 分钟").tag(1800)
                    Text("仅手动同步").tag(0)
                }
                .onChange(of: controller.syncIntervalSeconds) { _, _ in
                    controller.restartBackgroundSyncLoop()
                }
                Toggle("低电量模式自动降频省电", isOn: Binding(
                    get: { controller.syncScheduler.lowPowerAdaptiveEnabled },
                    set: { controller.syncScheduler.lowPowerAdaptiveEnabled = $0 }
                ))

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(syncRuntimeStatusLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let lastSync = controller.syncScheduler.lastSyncAt {
                            Text("上次同步：\(lastSync.formatted(date: .omitted, time: .shortened)) · \(controller.syncScheduler.lastSyncSummary ?? "就绪")")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Spacer()
                    if controller.syncIntervalSeconds > 0 {
                        Button(controller.syncScheduler.isPaused ? "恢复" : "暂停") {
                            controller.toggleScheduledSyncPause()
                        }
                        .controlSize(.small)
                    }
                    Button("立即同步") {
                        Task { await controller.syncNow() }
                    }
                    .controlSize(.small)
                    .disabled(controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing)
                }
            }

            Section("应用内在线更新") {
                UpdaterSettingsSectionView(updater: controller.updater)
            }

            Section("OAuth2 浏览器一键登录配置（可选）") {
                OAuthSettingsSectionView()
            }

            Section("已连接邮箱账号 (\(controller.inboxVM.accounts.count))") {
                if controller.inboxVM.accounts.isEmpty {
                    HStack {
                        Text("尚未添加邮箱账号")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("+ 添加更多邮箱") {
                            controller.showAddAccountModal = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    ForEach(controller.inboxVM.accounts) { acc in
                        HStack(spacing: 10) {
                            AccountAvatarView(account: acc, size: 26, avatarService: controller.avatarService)
                            VStack(alignment: .leading) {
                                Text(acc.displayName ?? acc.provider.displayName)
                                    .font(.callout.weight(.medium))
                                Text("\(acc.email) · \(acc.provider.protocolTag)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("重命名") {
                                renameDraft = acc.displayName ?? acc.provider.displayName
                                accountPendingRename = acc
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button("移除", role: .destructive) {
                                accountPendingDelete = acc
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("+ 添加更多邮箱") {
                            controller.showAddAccountModal = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 580, height: 600)
        .onAppear {
            controller.launchAtLogin.refreshStatus()
        }
        .alert("重命名邮箱", isPresented: Binding(
            get: { accountPendingRename != nil },
            set: { if !$0 { accountPendingRename = nil } }
        )) {
            TextField("例如：工作邮箱、常用 Gmail", text: $renameDraft)
            Button("取消", role: .cancel) { accountPendingRename = nil }
            Button("保存") {
                if let target = accountPendingRename {
                    Task { await controller.inboxVM.renameAccount(id: target.id, newName: renameDraft) }
                }
                accountPendingRename = nil
            }
        } message: {
            if let target = accountPendingRename {
                Text("设置 \(target.email) 在侧边栏的显示名称")
            }
        }
        .alert("确认移除此邮箱账号？", isPresented: Binding(
            get: { accountPendingDelete != nil },
            set: { if !$0 { accountPendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { accountPendingDelete = nil }
            Button("移除", role: .destructive) {
                if let target = accountPendingDelete {
                    Task {
                        try? await controller.coreClient.stopIdleWatch(accountId: target.id)
                        await controller.inboxVM.deleteAccount(
                            id: target.id,
                            keychainStore: controller.keychainStore,
                            avatarService: controller.avatarService
                        )
                        NotificationService.shared.updateDockBadge(unreadCount: controller.inboxVM.unreadTotalCount)
                    }
                }
                accountPendingDelete = nil
            }
        } message: {
            if let target = accountPendingDelete {
                Text("将移除 \(target.email) 及其本地缓存邮件和钥匙串凭据。")
            }
        }
    }
    private var syncRuntimeStatusLabel: String {
        if controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing {
            return "正在同步全部账号…"
        }
        if !controller.syncScheduler.isNetworkAvailable {
            return "网络离线 · 已暂停定时轮询"
        }
        if controller.syncScheduler.isPaused {
            return "定时收信已手动暂停"
        }
        let effective = controller.syncScheduler.effectiveIntervalSeconds
        if effective <= 0 {
            return "当前为仅手动同步模式"
        }
        if let next = controller.syncScheduler.nextSyncAt {
            let suffix = controller.syncScheduler.isLowPowerMode && controller.syncScheduler.lowPowerAdaptiveEnabled ? "（低电量降频中）" : ""
            return "下次定时收信：\(next.formatted(date: .omitted, time: .shortened))\(suffix)"
        }
        return "定时调度准备就绪"
    }
}

private struct OAuthSettingsSectionView: View {
    private let store = OAuthClientIdStore()
    @State private var gmailClientId = ""
    @State private var outlookClientId = ""
    @State private var savedHint = false

    var body: some View {
        TextField("Google OAuth2 Client ID", text: $gmailClientId)
            .textFieldStyle(.roundedBorder)
        TextField("Microsoft / Outlook OAuth2 Client ID", text: $outlookClientId)
            .textFieldStyle(.roundedBorder)
        HStack {
            if savedHint {
                Text("已保存")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
            Spacer()
            Button("清空") {
                gmailClientId = ""
                outlookClientId = ""
                store.saveClientId("", for: .gmail)
                store.saveClientId("", for: .outlook)
                savedHint = true
            }
            .buttonStyle(.bordered)
            Button("保存 Client ID") {
                store.saveClientId(gmailClientId, for: .gmail)
                store.saveClientId(outlookClientId, for: .outlook)
                savedHint = true
            }
            .buttonStyle(.borderedProminent)
        }
        .onAppear {
            gmailClientId = store.clientId(for: .gmail)
            outlookClientId = store.clientId(for: .outlook)
        }
    }
}

private struct UpdaterSettingsSectionView: View {
    @Bindable var updater: AppUpdaterService

    var body: some View {
        LabeledContent("当前版本") {
            Text("v\(updater.currentVersion) (Build \(updater.currentBuild))")
                .font(.callout.monospaced())
        }
        TextField("更新源 Feed URL (appcast.json)", text: $updater.feedURLString)
            .textFieldStyle(.roundedBorder)
        Toggle("启动时自动检查在线更新", isOn: $updater.autoCheckOnLaunch)
        HStack {
            Button("恢复默认 GitHub Releases 源") {
                updater.feedURLString = AppUpdaterService.defaultFeedURL
            }
            Spacer()
            Button(updater.isOperationActive ? "更新进行中…" : "立即检查更新") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(updater.isOperationActive)
        }
    }
}
