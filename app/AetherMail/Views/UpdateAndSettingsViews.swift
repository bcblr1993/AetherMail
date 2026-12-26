import AppKit
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications

// MARK: - Clean Update Modal

struct UpdateModalView: View {
    @Bindable var updater: AppUpdaterService

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("软件更新")
                            .font(.system(size: 15, weight: .semibold))
                        Text("当前版本 v\(updater.currentVersion) (Build \(updater.currentBuild))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Button {
                    updater.isPresented = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(AetherPalette.subtleSurface, in: Circle())
                }
                .buttonStyle(.plain)
            }

            HairlineDivider()

            stateBody

            HairlineDivider()

            HStack {
                Toggle("启动时自动检查", isOn: $updater.autoCheckOnLaunch)
                    .toggleStyle(.checkbox)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                actionButtons
            }
        }
        .padding(20)
        .frame(width: 480)
    }

    @ViewBuilder
    private var stateBody: some View {
        switch updater.state {
        case .idle:
            VStack(alignment: .leading, spacing: 6) {
                Text("通过 GitHub Releases 自动校验签名与 SHA-256 后安全升级。")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

        case .checking:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在检查新版本…")
                    .font(.callout)
            }
            .padding(.vertical, 8)

        case let .upToDate(ver):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("已是最新版本 (v\(ver))")
                        .font(.callout.weight(.semibold))
                    if let checked = updater.lastCheckedAt {
                        Text("上次检查：\(checked.formatted(date: .omitted, time: .shortened))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.vertical, 6)

        case let .available(manifest):
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("发现新版本 v\(manifest.version)")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    if let size = manifest.sizeBytes {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                ScrollView {
                    Text(manifest.notesMarkdown.isEmpty ? "包含界面优化与稳定性修复。" : manifest.notesMarkdown)
                        .font(.caption)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 140)
                .padding(12)
                .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                        .stroke(AetherPalette.hairline, lineWidth: 0.5)
                )

                Text("SHA-256: \(manifest.sha256)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

        case let .downloading(progress):
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("正在下载更新…")
                        .font(.callout.weight(.medium))
                    Spacer()
                    Text("\(Int((progress * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
            }
            .padding(.vertical, 8)

        case .verifying:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在校验 SHA-256 与代码签名…")
                    .font(.callout)
            }
            .padding(.vertical, 8)

        case let .readyToInstall(manifest, _):
            HStack(spacing: 10) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text("v\(manifest.version) 校验通过，准备安装并重启。")
                    .font(.callout)
            }

        case .installing:
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("正在安装更新并重启…")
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
            .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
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
            Button("下载并安装") {
                Task { await updater.downloadAndInstallUpdate() }
            }
            .buttonStyle(.borderedProminent)
        case .readyToInstall:
            Button("稍后") { updater.isPresented = false }
                .buttonStyle(.bordered)
            Button("立即重启安装") {
                Task { await updater.downloadAndInstallUpdate() }
            }
            .buttonStyle(.borderedProminent)
        case .failed:
            Button("关闭") { updater.isPresented = false }
                .buttonStyle(.bordered)
            if updater.lastAvailableManifest != nil {
                Button("重试") {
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
            Button(updater.isOperationActive ? "检查中…" : "检查更新") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
            .disabled(updater.isOperationActive)
        }
    }
}

// MARK: - Native Tabbed macOS Settings

struct SettingsView: View {
    @Bindable var controller: AppController
    @State private var accountPendingRename: AccountConfig?
    @State private var renameDraft = ""
    @State private var accountPendingDelete: AccountConfig?
    @State private var notificationsEnabled: Bool = NotificationService.shared.notificationsEnabled
    @State private var signatureEnabled: Bool = ReadingAndComposePreferences.shared.isSignatureEnabled
    @State private var signatureText: String = ReadingAndComposePreferences.shared.signatureText
    @State private var customPassphraseDraft = ""
    @State private var restoreSecretDraft = ""
    @State private var copiedRecoveryKeyHint = false
    @State private var vaultActionFeedback: String?
    @State private var newVipInput = ""
    @State private var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    @State private var isDefaultMailClient = false
    @State private var defaultMailFeedback: String?
    @State private var customTemplates: [ReplyTemplate] = ReadingAndComposePreferences.shared.customTemplates
    @State private var newTemplateTitle = ""
    @State private var newTemplateBody = ""
    @State private var healthStatuses: [String: String] = [:]
    @State private var healthSummaryText: String?
    @State private var isCheckingHealth = false

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("通用", systemImage: "gearshape") }

            accountsTab
                .tabItem { Label("账号", systemImage: "person.2") }

            syncAndStorageTab
                .tabItem { Label("同步与存储", systemImage: "arrow.triangle.2.circlepath") }

            cloudSyncTab
                .tabItem { Label("云同步", systemImage: "icloud") }

            updatesTab
                .tabItem { Label("更新", systemImage: "arrow.down.circle") }
        }
        .frame(width: 590, height: 490)
        .preferredColorScheme(controller.appearanceMode.colorScheme)
        .onAppear {
            controller.launchAtLogin.refreshStatus()
            isDefaultMailClient = DefaultMailAppService.isDefaultMailClient()
            Task { notificationAuthStatus = await NotificationService.shared.authorizationStatus() }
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

    // MARK: Tab 1: General

    private var generalTab: some View {
        Form {
            Section("外观与列表密度") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("主题外观")
                        .font(.callout)
                    HStack(spacing: 12) {
                        ForEach(AppAppearanceMode.allCases, id: \.self) { mode in
                            AppearanceTileButton(
                                mode: mode,
                                isSelected: controller.appearanceMode == mode
                            ) {
                                controller.appearanceMode = mode
                            }
                        }
                    }
                }
                .padding(.vertical, 4)

                Picker("邮件列表密度", selection: $controller.listDensity) {
                    ForEach(MailListDensity.allCases, id: \.self) { density in
                        Text(density.title).tag(density)
                    }
                }
                .pickerStyle(.segmented)
            }

            Section("启动与后台") {
                HStack {
                    Toggle("开机自动启动 AetherMail", isOn: Binding(
                        get: { controller.launchAtLogin.isEnabled },
                        set: { controller.launchAtLogin.setEnabled($0) }
                    ))
                    Spacer()
                    Text(controller.launchAtLogin.status.descriptionText)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(controller.launchAtLogin.status == .enabled ? .green : .secondary)
                }

                if controller.launchAtLogin.status == .requiresApproval {
                    HStack {
                        Text("需在系统「登录项」中手动允许")
                            .font(.caption)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("打开系统设置") {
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

                Toggle("开机时静默启动到菜单栏", isOn: Binding(
                    get: { controller.launchAtLogin.launchSilentlyAtLogin },
                    set: { controller.launchAtLogin.launchSilentlyAtLogin = $0 }
                ))

                Toggle("关闭主窗口后保持菜单栏常驻", isOn: Binding(
                    get: { controller.launchAtLogin.keepRunningInMenuBarOnClose },
                    set: { controller.launchAtLogin.keepRunningInMenuBarOnClose = $0 }
                ))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("默认邮件客户端（mailto:）")
                            .font(.callout)
                        Text(defaultMailFeedback ?? "支持点击网页邮箱链接及 aethermail:// 快捷指令直达")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    if isDefaultMailClient {
                        Text("已设为默认")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                    } else {
                        Button("设为默认") {
                            Task {
                                let err = await DefaultMailAppService.setAsDefaultMailClient()
                                isDefaultMailClient = DefaultMailAppService.isDefaultMailClient()
                                defaultMailFeedback = err ?? (isDefaultMailClient ? "已成功设为 macOS 默认邮件客户端" : nil)
                            }
                        }
                        .controlSize(.small)
                    }
                }
            }

            Section("智能推送与免打扰") {
                HStack {
                    Toggle("新邮件与验证码桌面通知", isOn: $notificationsEnabled)
                        .onChange(of: notificationsEnabled) { _, newValue in
                            NotificationService.shared.notificationsEnabled = newValue
                            controller.scheduleICloudBackupIfEnabled()
                        }
                    Spacer()
                    Button("测试推送") {
                        Task {
                            await NotificationService.shared.sendTestNotification()
                            notificationAuthStatus = await NotificationService.shared.authorizationStatus()
                        }
                    }
                    .controlSize(.small)
                }

                if notificationAuthStatus == .denied {
                    HStack {
                        Text("系统通知权限已关闭，请前往 macOS 通知设置开启")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("系统设置") {
                            NotificationService.shared.openSystemNotificationSettings()
                        }
                        .controlSize(.small)
                    }
                }

                Toggle("仅推送 VIP 发件人与验证码（专注模式）", isOn: Binding(
                    get: { controller.pushPrefs.vipOnlyNotifications },
                    set: {
                        controller.pushPrefs.vipOnlyNotifications = $0
                        controller.scheduleICloudBackupIfEnabled()
                    }
                ))

                Toggle("开启免打扰时段（夜间静默）", isOn: Binding(
                    get: { controller.pushPrefs.quietHoursEnabled },
                    set: {
                        controller.pushPrefs.quietHoursEnabled = $0
                        controller.scheduleICloudBackupIfEnabled()
                    }
                ))

                if controller.pushPrefs.quietHoursEnabled {
                    HStack(spacing: 10) {
                        Picker("开始", selection: Binding(
                            get: { controller.pushPrefs.quietStartHour },
                            set: {
                                controller.pushPrefs.quietStartHour = $0
                                controller.scheduleICloudBackupIfEnabled()
                            }
                        )) {
                            ForEach(0..<24, id: \.self) { h in
                                Text(String(format: "%02d:00", h)).tag(h)
                            }
                        }
                        Picker("结束", selection: Binding(
                            get: { controller.pushPrefs.quietEndHour },
                            set: {
                                controller.pushPrefs.quietEndHour = $0
                                controller.scheduleICloudBackupIfEnabled()
                            }
                        )) {
                            ForEach(0..<24, id: \.self) { h in
                                Text(String(format: "%02d:00", h)).tag(h)
                            }
                        }
                    }
                    Toggle("免打扰期间允许验证码穿透提醒", isOn: Binding(
                        get: { controller.pushPrefs.allowOtpDuringQuietHours },
                        set: {
                            controller.pushPrefs.allowOtpDuringQuietHours = $0
                            controller.scheduleICloudBackupIfEnabled()
                        }
                    ))
                    Toggle("免打扰期间允许 VIP 发件人穿透提醒", isOn: Binding(
                        get: { controller.pushPrefs.allowVipDuringQuietHours },
                        set: {
                            controller.pushPrefs.allowVipDuringQuietHours = $0
                            controller.scheduleICloudBackupIfEnabled()
                        }
                    ))
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        TextField("添加 VIP 邮箱或域名（如 boss@company.com 或 @github.com）", text: $newVipInput)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                            .onSubmit { addVipFromInput() }
                        Button("添加 VIP") { addVipFromInput() }
                            .controlSize(.small)
                            .disabled(newVipInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if !controller.pushPrefs.vipSenders.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(controller.pushPrefs.vipSenders, id: \.self) { pattern in
                                    HStack(spacing: 4) {
                                        Text(pattern)
                                            .font(.caption2)
                                        Button {
                                            controller.pushPrefs.removeVip(pattern)
                                            controller.scheduleICloudBackupIfEnabled()
                                        } label: {
                                            Image(systemName: "xmark")
                                                .font(.system(size: 8.5, weight: .semibold))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3)
                                    .background(Color.orange.opacity(0.12), in: Capsule())
                                    .foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                }
            }

            Section("邮件签名") {
                Toggle("写邮件与回复时自动附加签名", isOn: $signatureEnabled)
                    .onChange(of: signatureEnabled) { _, newValue in
                        ReadingAndComposePreferences.shared.isSignatureEnabled = newValue
                    }
                if signatureEnabled {
                    TextEditor(text: $signatureText)
                        .font(.caption)
                        .frame(height: 64)
                        .onChange(of: signatureText) { _, newValue in
                            ReadingAndComposePreferences.shared.signatureText = newValue
                        }
                }
            }

            Section("快捷回复模板（自动同步至 iCloud）") {
                ForEach(customTemplates) { tpl in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tpl.title)
                                .font(.caption.weight(.medium))
                            Text(tpl.body)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            ReadingAndComposePreferences.shared.removeTemplate(id: tpl.id)
                            customTemplates = ReadingAndComposePreferences.shared.customTemplates
                            controller.scheduleICloudBackupIfEnabled()
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    TextField("新模板标题（如：合同已回传）", text: $newTemplateTitle)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    HStack(spacing: 6) {
                        TextField("模板正文内容…", text: $newTemplateBody)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        Button("添加模板") {
                            ReadingAndComposePreferences.shared.addTemplate(title: newTemplateTitle, body: newTemplateBody)
                            customTemplates = ReadingAndComposePreferences.shared.customTemplates
                            newTemplateTitle = ""
                            newTemplateBody = ""
                            controller.scheduleICloudBackupIfEnabled()
                        }
                        .controlSize(.small)
                        .disabled(newTemplateTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newTemplateBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Tab 2: Accounts

    private var accountsTab: some View {
        Form {
            Section("已连接账号 (\(controller.inboxVM.accounts.count))") {
                if controller.inboxVM.accounts.isEmpty {
                    HStack {
                        Text("尚未添加邮箱账号")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("添加邮箱") {
                            controller.showAddAccountModal = true
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                } else {
                    ForEach(controller.inboxVM.accounts) { acc in
                        HStack(spacing: 10) {
                            AccountAvatarView(account: acc, size: 26, avatarService: controller.avatarService)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(acc.displayName ?? acc.provider.displayName)
                                    .font(.callout.weight(.medium))
                                Text(acc.email)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let health = healthStatuses[acc.id] {
                                    Text(health)
                                        .font(.caption2)
                                        .foregroundStyle(health.contains("缺失") || health.contains("异常") ? .orange : .green)
                                }
                            }
                            Spacer()
                            let isMuted = controller.pushPrefs.isAccountMuted(acc.id)
                            Button {
                                controller.pushPrefs.setAccountMuted(acc.id, muted: !isMuted)
                                controller.scheduleICloudBackupIfEnabled()
                            } label: {
                                Image(systemName: isMuted ? "bell.slash" : "bell")
                                    .font(.caption)
                                    .foregroundStyle(isMuted ? .secondary : Color.accentColor)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .help(isMuted ? "此账号推送已静音，点击开启" : "点击静音此账号的桌面推送")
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
                        if let healthSummaryText {
                            Text(healthSummaryText)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(isCheckingHealth ? "体检中…" : "连接体检") {
                            isCheckingHealth = true
                            Task {
                                let res = await controller.checkAccountHealth()
                                healthStatuses = res.statuses
                                healthSummaryText = "内核响应 \(res.corePingMs) ms · 已检测 \(res.statuses.count) 个账号"
                                isCheckingHealth = false
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isCheckingHealth)
                        Button("添加更多邮箱") {
                            controller.showAddAccountModal = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            Section("OAuth2 Client ID（可选）") {
                OAuthSettingsSectionView()
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Tab 3: Sync & Storage

    private var syncAndStorageTab: some View {
        Form {
            Section("定时收信与推送") {
                Toggle("IMAP IDLE 实时推送", isOn: $controller.idlePushEnabled)
                    .onChange(of: controller.idlePushEnabled) { _, _ in
                        Task { await controller.startIdleWatchersIfEnabled() }
                    }

                Picker("定时收信频率", selection: $controller.syncIntervalSeconds) {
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
                            Text("上次同步：\(lastSync.formatted(date: .omitted, time: .shortened))")
                                .font(.caption2.monospacedDigit())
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

            Section("历史范围与本地存储") {
                Picker("历史邮件同步范围", selection: $controller.historySyncDays) {
                    Text("最近 30 天").tag(30)
                    Text("最近 1 年（推荐）").tag(365)
                    Text("全部历史邮件").tag(0)
                }
                .onChange(of: controller.historySyncDays) { _, _ in
                    controller.startBackgroundBackfillLoop(forceRestart: true)
                }

                if let stats = controller.inboxVM.storageStats {
                    LabeledContent("已索引邮件") {
                        Text("\(stats.messageCount) 封")
                            .font(.callout.monospacedDigit())
                    }
                    LabeledContent("数据库 / 归档体积") {
                        let dbStr = ByteCountFormatter.string(fromByteCount: Int64(stats.sqliteBytes), countStyle: .file)
                        let blobStr = ByteCountFormatter.string(fromByteCount: Int64(stats.physicalBlobBytes), countStyle: .file)
                        Text("\(dbStr) + \(blobStr)")
                            .font(.callout.monospacedDigit())
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("压缩存储并刷新智能提取")
                            .font(.callout)
                        if let summary = controller.lastCompactSummary {
                            Text(summary)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else {
                            Text("回收 SQLite 空闲空间并清理历史误报账单")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    Spacer()
                    Button {
                        Task { await controller.compactStorageAndRefresh(reextractSmartData: true) }
                    } label: {
                        if controller.isCompactingStorage {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("立即优化")
                        }
                    }
                    .controlSize(.small)
                    .disabled(controller.isCompactingStorage)
                }

                HStack {
                    Text(controller.inboxVM.isBackfillingHistory
                         ? "正在回填历史邮件（已拉取 \(controller.inboxVM.backfillFetchedTotal) 封）"
                         : "手动拉取更早的历史邮件")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if controller.inboxVM.isBackfillingHistory || controller.inboxVM.isBackfillPaused {
                        Button(controller.inboxVM.isBackfillPaused ? "继续" : "暂停") {
                            controller.toggleBackfillPause()
                        }
                        .controlSize(.small)
                    } else {
                        Button("拉取更早邮件") {
                            controller.startBackgroundBackfillLoop(forceRestart: true)
                        }
                        .controlSize(.small)
                        .disabled(controller.inboxVM.accounts.isEmpty)
                    }
                }
            }

            Section("运行诊断（不含邮件正文与密码）") {
                HStack {
                    Text("已记录 \(DiagnosticLogBuffer.shared.snapshot().count) 条脱敏运行日志")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("导出诊断报告…") {
                        exportDiagnostics()
                    }
                    .controlSize(.small)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: Tab 4: iCloud Encrypted Sync

    private var cloudSyncTab: some View {
        let sync = controller.iCloudSync
        return Form {
            Section("iCloud 端到端加密配置同步（AES-256-GCM）") {
                LabeledContent("iCloud 云盘状态") {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(sync.isICloudDriveAvailable ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(sync.isICloudDriveAvailable ? "已连接 iCloud 云盘" : "未检测到 iCloud 云盘")
                            .font(.caption)
                            .foregroundStyle(sync.isICloudDriveAvailable ? .primary : .secondary)
                    }
                }

                Toggle("自动加密同步账号、凭据、规则与偏好到 iCloud", isOn: Binding(
                    get: { sync.isEnabled },
                    set: { enabled in
                        sync.isEnabled = enabled
                        if enabled {
                            controller.scheduleICloudBackupIfEnabled()
                        }
                    }
                ))
                .disabled(!sync.isICloudDriveAvailable)

                Toggle("卸载重装或新环境空配置启动时自动解密恢复", isOn: Binding(
                    get: { sync.autoRestoreOnEmptyLaunch },
                    set: { sync.autoRestoreOnEmptyLaunch = $0 }
                ))

                if let summary = sync.remoteVaultSummary {
                    LabeledContent("云端加密快照") {
                        Text("\(summary.accountCount) 账号 · \(summary.ruleCount) 规则 · \(summary.updatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }

                HStack(spacing: 8) {
                    Button(sync.isSyncing ? "同步中…" : "立即加密上传") {
                        let err = controller.backupConfigToICloud()
                        vaultActionFeedback = err ?? sync.statusMessage
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!sync.isICloudDriveAvailable || sync.isSyncing)

                    Button("从 iCloud 恢复") {
                        let secret = restoreSecretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        Task {
                            let err = await controller.restoreConfigFromICloud(
                                passphraseOrRecoveryKey: secret.isEmpty ? nil : secret
                            )
                            vaultActionFeedback = err ?? "已成功从 iCloud 加密备份恢复配置"
                            if err == nil {
                                restoreSecretDraft = ""
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!sync.isICloudDriveAvailable || sync.remoteVaultSummary == nil)

                    Spacer()
                }

                if sync.remoteVaultSummary != nil && !sync.canAutoDecrypt {
                    SecureField("输入同步口令或恢复密钥以解锁云端备份", text: $restoreSecretDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                }

                if let msg = vaultActionFeedback ?? sync.lastErrorMessage ?? sync.statusMessage {
                    Text(msg)
                        .font(.caption2)
                        .foregroundStyle(sync.lastErrorMessage != nil ? .orange : .secondary)
                }
            }

            Section("加密密钥与跨设备恢复") {
                LabeledContent("当前加密方式") {
                    Text(sync.usesCustomPassphrase ? "自定义口令 (PBKDF2-SHA256) + 钥匙串缓存" : "自动钥匙串主密钥 (256-bit)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Text("跨 Mac 换机时可用恢复密钥一键解密，本机卸载重装自动免密解密。")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Button(copiedRecoveryKeyHint ? "已复制密钥" : "复制恢复密钥") {
                        if let keyStr = sync.currentRecoveryKeyString() {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(keyStr, forType: .string)
                            copiedRecoveryKeyHint = true
                            Task {
                                try? await Task.sleep(nanoseconds: 2_200_000_000)
                                copiedRecoveryKeyHint = false
                            }
                        }
                    }
                    .controlSize(.small)
                }

                HStack(spacing: 8) {
                    SecureField("可选：设置自定义同步口令（跨设备免抄恢复密钥）", text: $customPassphraseDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.caption)
                    Button("应用口令") {
                        let pass = customPassphraseDraft
                        do {
                            try sync.configureCustomPassphrase(pass, payload: controller.buildSyncVaultPayload())
                            customPassphraseDraft = ""
                            vaultActionFeedback = sync.statusMessage
                        } catch {
                            vaultActionFeedback = error.localizedDescription
                        }
                    }
                    .controlSize(.small)
                    .disabled(customPassphraseDraft.trimmingCharacters(in: .whitespacesAndNewlines).count < 6)
                }
            }

            Section("离线加密备份文件 (.aethervault)") {
                HStack {
                    Button("导出加密配置…") {
                        exportLocalEncryptedVault()
                    }
                    .controlSize(.small)

                    Button("导入并恢复…") {
                        importLocalEncryptedVault()
                    }
                    .controlSize(.small)

                    Spacer()
                    Text("所有账号密码与授权码均经过 AES-256-GCM 加密")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            controller.iCloudSync.refreshRemoteStatus()
        }
    }

    private func exportLocalEncryptedVault() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AetherMail-Backup-v\(controller.updater.currentVersion).aethervault"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            do {
                try controller.iCloudSync.exportEncryptedBackup(payload: controller.buildSyncVaultPayload(), to: dest)
                vaultActionFeedback = "已导出加密配置备份至 \(dest.lastPathComponent)"
            } catch {
                vaultActionFeedback = error.localizedDescription
            }
        }
    }

    private func importLocalEncryptedVault() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let src = panel.url {
            let secret = restoreSecretDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            Task {
                do {
                    let payload = try controller.iCloudSync.importEncryptedBackup(
                        from: src,
                        passphraseOrRecoveryKey: secret.isEmpty ? nil : secret
                    )
                    let stats = try await controller.applyRestoredVaultPayload(payload)
                    vaultActionFeedback = "已从本地加密文件恢复 \(stats.accounts) 个账号与 \(stats.rules) 条规则"
                } catch {
                    vaultActionFeedback = error.localizedDescription
                }
            }
        }
    }

    // MARK: Tab 5: Updates

    private var updatesTab: some View {
        Form {
            Section("应用内在线更新") {
                UpdaterSettingsSectionView(updater: controller.updater)
            }
        }
        .formStyle(.grouped)
    }

    private func addVipFromInput() {
        let trimmed = newVipInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        controller.pushPrefs.addVip(trimmed)
        newVipInput = ""
        controller.scheduleICloudBackupIfEnabled()
    }

    private func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "AetherMail-Diagnostics-v\(controller.updater.currentVersion).txt"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            let report = AppLogger.exportDiagnosticsReport(
                appVersion: controller.updater.currentVersion,
                buildNumber: "\(controller.updater.currentBuild)",
                accountCount: controller.inboxVM.accounts.count,
                storageStats: controller.inboxVM.storageStats,
                lastSyncSummary: controller.syncScheduler.lastSyncSummary
            )
            try? report.write(to: dest, atomically: true, encoding: .utf8)
        }
    }

    private var syncRuntimeStatusLabel: String {
        if controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing {
            return "正在同步…"
        }
        if !controller.syncScheduler.isNetworkAvailable {
            return "网络离线"
        }
        if controller.syncScheduler.isPaused {
            return "定时收信已暂停"
        }
        let effective = controller.syncScheduler.effectiveIntervalSeconds
        if effective <= 0 {
            return "仅手动同步"
        }
        if let next = controller.syncScheduler.nextSyncAt {
            let suffix = controller.syncScheduler.isLowPowerMode && controller.syncScheduler.lowPowerAdaptiveEnabled ? "（省电模式）" : ""
            return "下次同步：\(next.formatted(date: .omitted, time: .shortened))\(suffix)"
        }
        return "定时调度就绪"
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
        TextField("Microsoft OAuth2 Client ID", text: $outlookClientId)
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
            .controlSize(.small)
            Button("保存") {
                store.saveClientId(gmailClientId, for: .gmail)
                store.saveClientId(outlookClientId, for: .outlook)
                savedHint = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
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
                .font(.callout.monospacedDigit())
        }
        TextField("更新源 URL (appcast.json)", text: $updater.feedURLString)
            .textFieldStyle(.roundedBorder)
        Toggle("启动时自动检查更新", isOn: $updater.autoCheckOnLaunch)
        HStack {
            Button("恢复默认源") {
                updater.feedURLString = AppUpdaterService.defaultFeedURL
            }
            .controlSize(.small)
            Spacer()
            Button(updater.isOperationActive ? "检查中…" : "检查更新") {
                Task { await updater.checkForUpdates(userInitiated: true) }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(updater.isOperationActive)
        }
    }
}

private struct AppearanceTileButton: View {
    let mode: AppAppearanceMode
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                tilePreview
                    .frame(width: 82, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.primary.opacity(0.14), lineWidth: 0.5)
                    )
                    .padding(3)
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(isSelected ? Color.accentColor : Color.clear, lineWidth: 2)
                    )

                Text(mode.title)
                    .font(.caption.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? .primary : .secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var tilePreview: some View {
        switch mode {
        case .system:
            HStack(spacing: 0) {
                miniCanvas(dark: false)
                miniCanvas(dark: true)
            }
        case .light:
            miniCanvas(dark: false)
        case .dark:
            miniCanvas(dark: true)
        }
    }

    private func miniCanvas(dark: Bool) -> some View {
        let bg = dark ? Color(red: 0.11, green: 0.11, blue: 0.13) : Color(red: 0.96, green: 0.97, blue: 0.98)
        let card = dark ? Color.white.opacity(0.10) : Color.white
        let bar = dark ? Color.white.opacity(0.24) : Color.black.opacity(0.16)
        return ZStack(alignment: .topLeading) {
            bg
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(Color.accentColor.opacity(0.82))
                    .frame(width: 18, height: 4)
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(card)
                    .frame(height: 12)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(bar)
                            .frame(width: 24, height: 3)
                            .padding(.leading, 4)
                    }
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(card)
                    .frame(height: 12)
            }
            .padding(6)
        }
    }
}
