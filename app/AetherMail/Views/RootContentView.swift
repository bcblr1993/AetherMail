import AppKit
import Network
import Observation
import SwiftUI

@MainActor
@Observable
public final class AppController {
    private static let historySyncDaysKey = "AetherMail.HistorySyncDays"
    private static let idlePushEnabledKey = "AetherMail.IdlePushEnabled"

    public var coreClient: any CoreClientProtocol
    public let keychainStore: KeychainStore
    public let sanitizer: HTMLSanitizer
    public let updater: AppUpdaterService
    public let avatarService: AccountAvatarService
    public let launchAtLogin: LaunchAtLoginService
    public let syncScheduler: BackgroundSyncScheduler
    public let iCloudSync: ICloudConfigSyncService
    public let pushPrefs: PushPreferencesStore
    public var isDemoMode: Bool
    public var syncIntervalSeconds: Int {
        get { syncScheduler.intervalSeconds }
        set {
            syncScheduler.intervalSeconds = newValue
            scheduleICloudBackupIfEnabled()
        }
    }
    public var historySyncDays: Int {
        didSet {
            UserDefaults.standard.set(historySyncDays, forKey: Self.historySyncDaysKey)
            scheduleICloudBackupIfEnabled()
        }
    }
    public var idlePushEnabled: Bool {
        didSet {
            UserDefaults.standard.set(idlePushEnabled, forKey: Self.idlePushEnabledKey)
            scheduleICloudBackupIfEnabled()
        }
    }

    public var inboxVM: InboxViewModel
    public var searchVM: SearchViewModel
    public var rulesVM: RulesViewModel
    public var composeVM: ComposeViewModel
    public var showAddAccountModal: Bool = false
    public var showShortcutsModal: Bool = false
    public var showInMailFindBar: Bool = false
    public var pendingScheduledSends: [ScheduledSendItem] = []
    public var isCompactingStorage: Bool = false
    public var lastCompactSummary: String?
    public var appearanceMode: AppAppearanceMode = ReadingAndComposePreferences.shared.appearanceMode {
        didSet {
            ReadingAndComposePreferences.shared.appearanceMode = appearanceMode
            scheduleICloudBackupIfEnabled()
        }
    }
    public var listDensity: MailListDensity = ReadingAndComposePreferences.shared.listDensity {
        didSet {
            ReadingAndComposePreferences.shared.listDensity = listDensity
            scheduleICloudBackupIfEnabled()
        }
    }
    public var readingZoomScale: Double = ReadingAndComposePreferences.shared.readingZoomScale {
        didSet {
            let clamped = ReadingAndComposePreferences.clampZoom(readingZoomScale)
            if abs(clamped - readingZoomScale) > 0.001 {
                readingZoomScale = clamped
            }
            ReadingAndComposePreferences.shared.readingZoomScale = clamped
            scheduleICloudBackupIfEnabled()
        }
    }

    public func zoomInReading() { readingZoomScale = ReadingAndComposePreferences.clampZoom(readingZoomScale + 0.1) }
    public func zoomOutReading() { readingZoomScale = ReadingAndComposePreferences.clampZoom(readingZoomScale - 0.1) }
    public func resetReadingZoom() { readingZoomScale = 1.0 }

    private let draftStorage: FileDraftStorage
    private let snoozeStore: SnoozeStore
    private let scheduledSendStore: ScheduledSendStore
    private var eventLoopTask: Task<Void, Never>?
    private var backfillTask: Task<Void, Never>?
    private var snoozeCheckTask: Task<Void, Never>?
    private var iCloudBackupDebounceTask: Task<Void, Never>?
    private var isRestoringFromICloud = false
    private var pathMonitor: NWPathMonitor?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var wakeReconnectTask: Task<Void, Never>?
    private var hasCompletedInitialSync = false
    private var hasBootstrapped = false

    public init(seedDemo: Bool = CommandLine.arguments.contains("--seed-demo")) {
        let isXCTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let effectiveDemo = seedDemo || isXCTestHost
        self.keychainStore = KeychainStore()
        self.sanitizer = HTMLSanitizer()
        self.updater = AppUpdaterService()
        self.avatarService = AccountAvatarService()
        self.launchAtLogin = LaunchAtLoginService()
        self.syncScheduler = BackgroundSyncScheduler()
        self.isDemoMode = effectiveDemo
        let savedHistoryDays = UserDefaults.standard.object(forKey: Self.historySyncDaysKey) as? Int
        self.historySyncDays = savedHistoryDays ?? 365
        if UserDefaults.standard.object(forKey: Self.idlePushEnabledKey) != nil {
            self.idlePushEnabled = UserDefaults.standard.bool(forKey: Self.idlePushEnabledKey)
        } else {
            self.idlePushEnabled = true
        }

        let dataDir: URL
        let appDir: URL
        if let dirFlagIdx = CommandLine.arguments.firstIndex(of: "--data-dir"),
           dirFlagIdx + 1 < CommandLine.arguments.count {
            dataDir = URL(fileURLWithPath: CommandLine.arguments[dirFlagIdx + 1], isDirectory: true)
            appDir = dataDir.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            self.draftStorage = FileDraftStorage(fileURL: appDir.appendingPathComponent("draft.json"))
        } else {
            let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            appDir = supportDir.appendingPathComponent("AetherMail", isDirectory: true)
            dataDir = appDir.appendingPathComponent("data", isDirectory: true)
            try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
            self.draftStorage = FileDraftStorage(fileURL: appDir.appendingPathComponent("draft.json"))
        }
        let isIsolatedRun = effectiveDemo
            || CommandLine.arguments.contains("--capture-ui")
            || CommandLine.arguments.contains("--data-dir")
        if isIsolatedRun {
            let isolatedSuite = UserDefaults(suiteName: "com.aethermail.isolated-sync") ?? .standard
            self.iCloudSync = ICloudConfigSyncService(
                vaultFileURL: appDir.appendingPathComponent("icloud-vault-isolated.aethervault"),
                keyStore: InMemoryVaultKeyStore(),
                defaults: isolatedSuite
            )
            self.pushPrefs = PushPreferencesStore(defaults: isolatedSuite)
        } else {
            self.iCloudSync = ICloudConfigSyncService()
            self.pushPrefs = PushPreferencesStore()
        }
        self.snoozeStore = SnoozeStore(fileURL: effectiveDemo ? nil : appDir.appendingPathComponent("snoozes.json"))
        self.scheduledSendStore = ScheduledSendStore(fileURL: effectiveDemo ? nil : appDir.appendingPathComponent("scheduled-sends.json"))
        self.pendingScheduledSends = scheduledSendStore.allItems()

        let client: any CoreClientProtocol
        var initFailure: String?
        if effectiveDemo {
            client = DemoCoreClient()
        } else {
            do {
                client = try AetherCoreClient(config: CoreConfig(dataDir: dataDir.path, logLevel: "info", enableSearch: true))
            } catch {
                client = DemoCoreClient()
                initFailure = "本地存储引擎初始化失败：\(error.localizedDescription)"
            }
        }

        self.coreClient = client
        let vm = InboxViewModel(coreClient: client, snoozeStore: snoozeStore)
        vm.errorMessage = initFailure
        self.inboxVM = vm
        self.searchVM = SearchViewModel(coreClient: client)
        self.rulesVM = RulesViewModel(coreClient: client)
        self.composeVM = ComposeViewModel(coreClient: client, draftStorage: draftStorage)
    }

    public func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true
        NotificationService.shared.configureIfAvailable()
        NotificationService.shared.onOpenMessage = { [weak self] messageId in
            guard let self else { return }
            Task { await self.inboxVM.selectMessage(id: messageId) }
        }
        NotificationService.shared.onMarkRead = { [weak self] messageId in
            guard let self else { return }
            Task {
                try? await self.coreClient.mutateMessages(messageIds: [messageId], mutation: .markRead(true))
                await self.inboxVM.loadInitial(preservingError: true)
                NotificationService.shared.updateDockBadge(unreadCount: self.inboxVM.unreadTotalCount)
            }
        }
        NotificationService.shared.onArchiveMessage = { [weak self] messageId in
            guard let self else { return }
            Task {
                await self.inboxVM.archiveMessage(id: messageId)
                NotificationService.shared.updateDockBadge(unreadCount: self.inboxVM.unreadTotalCount)
            }
        }
        NotificationService.shared.onSnoozeOneHour = { [weak self] messageId in
            guard let self else { return }
            Task {
                await self.inboxVM.snoozeMessage(id: messageId, until: SnoozePreset.oneHour.targetDate())
                NotificationService.shared.updateDockBadge(unreadCount: self.inboxVM.unreadTotalCount)
            }
        }

        AppLogger.record(category: "lifecycle", "Bootstrap started (demo=\(isDemoMode))")
        await inboxVM.loadInitial(preservingError: inboxVM.errorMessage != nil)
        await rulesVM.loadRules()
        AppLogger.record(category: "lifecycle", "Initial load: accounts=\(inboxVM.accounts.count), messages=\(inboxVM.messages.count)")
        hasCompletedInitialSync = !inboxVM.messages.isEmpty
        NotificationService.shared.updateDockBadge(unreadCount: inboxVM.unreadTotalCount)
        startEventLoop()
        restartBackgroundSyncLoop()
        installWakeAndNetworkMonitors()
        startSnoozeCheckLoop()

        if !CommandLine.arguments.contains("--capture-ui") {
            if !isDemoMode {
                AppUpdaterService.clearPendingUpdateMarker()
            }
            if !isDemoMode && inboxVM.accounts.isEmpty {
                iCloudSync.refreshRemoteStatus()
                if iCloudSync.remoteVaultSummary != nil && iCloudSync.autoRestoreOnEmptyLaunch {
                    if iCloudSync.canAutoDecrypt {
                        let restoreErr = await restoreConfigFromICloud(passphraseOrRecoveryKey: nil, silentOnEmpty: true)
                        if restoreErr == nil && !inboxVM.accounts.isEmpty {
                            showAddAccountModal = false
                        } else {
                            showAddAccountModal = true
                        }
                    } else {
                        iCloudSync.needsUnlockToRestore = true
                        showAddAccountModal = true
                    }
                } else {
                    showAddAccountModal = true
                }
            }
            if !isDemoMode && !inboxVM.accounts.isEmpty {
                Task {
                    await NotificationService.shared.requestAuthorization()
                    await syncNow()
                    await startIdleWatchersIfEnabled()
                    startBackgroundBackfillLoop()
                }
            }
            if updater.autoCheckOnLaunch {
                Task { await updater.checkForUpdates(userInitiated: false) }
            }
        }
    }

    private func startSnoozeCheckLoop() {
        snoozeCheckTask?.cancel()
        guard !CommandLine.arguments.contains("--capture-ui") else { return }
        snoozeCheckTask = Task(priority: .utility) { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                let due = await self.inboxVM.processDueSnoozes()
                for item in due {
                    await NotificationService.shared.notifyNewMessage(
                        from: "稍后提醒",
                        subject: item.subject,
                        snippet: "您设置的待办提醒邮件已重新回到收件箱",
                        accountName: nil,
                        messageId: item.messageId
                    )
                }
                if !due.isEmpty {
                    NotificationService.shared.updateDockBadge(unreadCount: self.inboxVM.unreadTotalCount)
                }
                await self.processDueScheduledSends()
                try? await Task.sleep(nanoseconds: 30_000_000_000)
            }
        }
    }

    public func scheduleOutboundEmail(_ compose: ComposeMessage, at targetDate: Date) {
        let item = ScheduledSendItem(compose: compose, scheduledAt: targetDate)
        scheduledSendStore.enqueue(item)
        pendingScheduledSends = scheduledSendStore.allItems()
        inboxVM.toastMessage = "已安排定时发送：\(targetDate.formatted(date: .abbreviated, time: .shortened))"
    }

    public func cancelScheduledSendToDraft(id: String) {
        guard let item = scheduledSendStore.remove(id: id) else { return }
        pendingScheduledSends = scheduledSendStore.allItems()
        composeVM.openPrefilled(
            accounts: inboxVM.accounts,
            to: item.compose.to.map(\.address).joined(separator: ", "),
            cc: item.compose.cc.map(\.address).joined(separator: ", "),
            bcc: item.compose.bcc.map(\.address).joined(separator: ", "),
            subject: item.compose.subject,
            body: item.compose.textBody ?? ""
        )
        composeVM.selectedAccountId = item.compose.accountId
        composeVM.attachments = item.compose.attachments
        inboxVM.toastMessage = "已取消定时发送并转回草稿"
    }

    public func sendScheduledItemNow(id: String) async {
        guard let item = pendingScheduledSends.first(where: { $0.id == id }) else { return }
        await dispatchScheduledItem(item)
    }

    public func processDueScheduledSends(asOf now: Date = Date()) async {
        let due = scheduledSendStore.dueItems(asOf: now)
        for item in due {
            await dispatchScheduledItem(item)
        }
    }

    private func dispatchScheduledItem(_ item: ScheduledSendItem) async {
        guard let acc = inboxVM.accounts.first(where: { $0.id == item.compose.accountId }),
              let creds = loadCredentials(for: acc) else {
            scheduledSendStore.markError(id: item.id, error: "发件账号凭据缺失")
            pendingScheduledSends = scheduledSendStore.allItems()
            return
        }
        do {
            try await coreClient.sendMessage(item.compose, credentials: creds, localRef: item.id)
            scheduledSendStore.remove(id: item.id)
            pendingScheduledSends = scheduledSendStore.allItems()
            inboxVM.toastMessage = "定时邮件「\(String(item.compose.subject.prefix(18)))」已发出"
        } catch {
            let msg = FriendlyErrorTranslator.translate(error, provider: acc.provider).summary
            scheduledSendStore.markError(id: item.id, error: msg)
            pendingScheduledSends = scheduledSendStore.allItems()
        }
    }

    public func checkAccountHealth() async -> (corePingMs: Int, statuses: [String: String]) {
        let start = Date()
        let pingOk = (try? await coreClient.ping()) != nil
        let latencyMs = max(1, Int((Date().timeIntervalSince(start) * 1000).rounded()))
        var result: [String: String] = [:]
        for acc in inboxVM.accounts {
            if !pingOk {
                result[acc.id] = "核心引擎异常"
            } else if let _ = loadCredentials(for: acc) {
                let mutedTag = pushPrefs.isAccountMuted(acc.id) ? " · 已静音" : ""
                result[acc.id] = "健康 · 凭据就绪\(mutedTag)"
            } else {
                result[acc.id] = "钥匙串凭据缺失，请重新接入"
            }
        }
        return (latencyMs, result)
    }

    public func buildSyncVaultPayload() -> SyncVaultPayload {
        let oauthStore = OAuthClientIdStore()
        let entries: [SyncedAccountEntry] = inboxVM.accounts.map { acc in
            let pwd = try? keychainStore.loadPassword(accountId: acc.id)
            let tokens = try? keychainStore.loadOAuthTokens(accountId: acc.id)
            return SyncedAccountEntry(config: acc, password: pwd, oauthTokens: tokens)
        }
        let prefs = SyncedPreferences(
            syncIntervalSeconds: syncIntervalSeconds,
            historySyncDays: historySyncDays,
            idlePushEnabled: idlePushEnabled,
            lowPowerAdaptiveEnabled: syncScheduler.lowPowerAdaptiveEnabled,
            notificationsEnabled: NotificationService.shared.notificationsEnabled,
            appearanceModeRaw: appearanceMode.rawValue,
            listDensityRaw: listDensity.rawValue,
            readingZoomScale: readingZoomScale,
            isSignatureEnabled: ReadingAndComposePreferences.shared.isSignatureEnabled,
            signatureText: ReadingAndComposePreferences.shared.signatureText,
            launchSilentlyAtLogin: launchAtLogin.launchSilentlyAtLogin,
            keepRunningInMenuBarOnClose: launchAtLogin.keepRunningInMenuBarOnClose,
            autoCheckOnLaunch: updater.autoCheckOnLaunch,
            feedURLString: updater.feedURLString,
            gmailOAuthClientId: oauthStore.clientId(for: .gmail),
            outlookOAuthClientId: oauthStore.clientId(for: .outlook),
            vipSenders: pushPrefs.vipSenders,
            mutedAccountIds: Array(pushPrefs.mutedAccountIds).sorted(),
            quietHoursEnabled: pushPrefs.quietHoursEnabled,
            quietStartHour: pushPrefs.quietStartHour,
            quietEndHour: pushPrefs.quietEndHour,
            allowOtpDuringQuietHours: pushPrefs.allowOtpDuringQuietHours,
            allowVipDuringQuietHours: pushPrefs.allowVipDuringQuietHours,
            vipOnlyNotifications: pushPrefs.vipOnlyNotifications,
            customTemplates: ReadingAndComposePreferences.shared.customTemplates
        )
        return SyncVaultPayload(
            exportedAt: Date(),
            deviceName: Host.current().localizedName ?? "Mac",
            appVersion: updater.currentVersion,
            accounts: entries,
            rules: rulesVM.rules,
            snoozes: snoozeStore.allEntries(),
            preferences: prefs
        )
    }

    public func scheduleICloudBackupIfEnabled() {
        guard !isDemoMode,
              !isRestoringFromICloud,
              iCloudSync.isEnabled,
              iCloudSync.isICloudDriveAvailable,
              !CommandLine.arguments.contains("--capture-ui") else {
            return
        }
        iCloudBackupDebounceTask?.cancel()
        iCloudBackupDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled else { return }
            let payload = self.buildSyncVaultPayload()
            guard !payload.accounts.isEmpty || !payload.rules.isEmpty else { return }
            _ = try? self.iCloudSync.backupNow(payload: payload)
        }
    }

    @discardableResult
    public func backupConfigToICloud() -> String? {
        let payload = buildSyncVaultPayload()
        do {
            try iCloudSync.backupNow(payload: payload)
            inboxVM.toastMessage = "已加密同步配置到 iCloud（\(payload.accounts.count) 个账号）"
            return nil
        } catch {
            inboxVM.errorMessage = error.localizedDescription
            return error.localizedDescription
        }
    }

    @discardableResult
    public func restoreConfigFromICloud(
        passphraseOrRecoveryKey: String? = nil,
        silentOnEmpty: Bool = false
    ) async -> String? {
        do {
            let payload = try iCloudSync.restorePayload(passphraseOrRecoveryKey: passphraseOrRecoveryKey)
            let stats = try await applyRestoredVaultPayload(payload)
            inboxVM.toastMessage = "已从 iCloud 加密备份自动恢复 \(stats.accounts) 个账号与 \(stats.rules) 条规则"
            return nil
        } catch {
            if !silentOnEmpty {
                inboxVM.errorMessage = error.localizedDescription
            }
            return error.localizedDescription
        }
    }

    public func applyRestoredVaultPayload(_ payload: SyncVaultPayload) async throws -> (accounts: Int, rules: Int, snoozes: Int) {
        isRestoringFromICloud = true
        defer { isRestoringFromICloud = false }

        var restoredAccounts = 0
        for entry in payload.accounts {
            _ = try await coreClient.upsertAccount(entry.config)
            if let pwd = entry.password, !pwd.isEmpty {
                try? keychainStore.savePassword(pwd, accountId: entry.config.id)
            }
            if let tokens = entry.oauthTokens {
                try? keychainStore.saveOAuthTokens(tokens, accountId: entry.config.id)
            }
            restoredAccounts += 1
        }

        var restoredRules = 0
        for rule in payload.rules {
            _ = try await coreClient.saveRule(rule)
            restoredRules += 1
        }

        for snooze in payload.snoozes {
            snoozeStore.snooze(snooze)
        }

        let p = payload.preferences
        syncIntervalSeconds = p.syncIntervalSeconds
        historySyncDays = p.historySyncDays
        idlePushEnabled = p.idlePushEnabled
        syncScheduler.lowPowerAdaptiveEnabled = p.lowPowerAdaptiveEnabled
        NotificationService.shared.notificationsEnabled = p.notificationsEnabled
        if let mode = AppAppearanceMode(rawValue: p.appearanceModeRaw) {
            appearanceMode = mode
        }
        if let density = MailListDensity(rawValue: p.listDensityRaw) {
            listDensity = density
        }
        readingZoomScale = p.readingZoomScale
        ReadingAndComposePreferences.shared.isSignatureEnabled = p.isSignatureEnabled
        ReadingAndComposePreferences.shared.signatureText = p.signatureText
        launchAtLogin.launchSilentlyAtLogin = p.launchSilentlyAtLogin
        launchAtLogin.keepRunningInMenuBarOnClose = p.keepRunningInMenuBarOnClose
        updater.autoCheckOnLaunch = p.autoCheckOnLaunch
        if !p.feedURLString.isEmpty {
            updater.feedURLString = p.feedURLString
        }
        let oauthStore = OAuthClientIdStore()
        if !p.gmailOAuthClientId.isEmpty {
            oauthStore.saveClientId(p.gmailOAuthClientId, for: .gmail)
        }
        if !p.outlookOAuthClientId.isEmpty {
            oauthStore.saveClientId(p.outlookOAuthClientId, for: .outlook)
        }
        pushPrefs.vipSenders = p.vipSenders
        pushPrefs.mutedAccountIds = Set(p.mutedAccountIds)
        pushPrefs.quietHoursEnabled = p.quietHoursEnabled
        pushPrefs.quietStartHour = p.quietStartHour
        pushPrefs.quietEndHour = p.quietEndHour
        pushPrefs.allowOtpDuringQuietHours = p.allowOtpDuringQuietHours
        pushPrefs.allowVipDuringQuietHours = p.allowVipDuringQuietHours
        pushPrefs.vipOnlyNotifications = p.vipOnlyNotifications
        if let templates = p.customTemplates, !templates.isEmpty {
            ReadingAndComposePreferences.shared.customTemplates = templates
        }

        await inboxVM.loadInitial(preservingError: false)
        await rulesVM.loadRules()
        NotificationService.shared.updateDockBadge(unreadCount: inboxVM.unreadTotalCount)
        restartBackgroundSyncLoop()
        AppLogger.record(category: "sync", "Restored iCloud encrypted vault: accounts=\(restoredAccounts) rules=\(restoredRules) snoozes=\(payload.snoozes.count)")
        return (restoredAccounts, restoredRules, payload.snoozes.count)
    }

    public func handleIncomingURL(_ url: URL) async {
        guard let action = MailURLRouter.parse(url) else { return }
        switch action {
        case let .compose(to, cc, bcc, subject, body):
            composeVM.openPrefilled(
                accounts: inboxVM.accounts,
                to: to,
                cc: cc,
                bcc: bcc,
                subject: subject,
                body: body
            )
        case let .search(query):
            searchVM.open()
            if !query.isEmpty {
                searchVM.query = query
                await searchVM.executeSearchNow()
            }
        case let .openMessage(messageId):
            await inboxVM.jumpToMessage(id: messageId)
        case .syncAll:
            await syncNow()
        }
    }

    public func switchToDemoMode() async {
        syncScheduler.stop()
        backfillTask?.cancel()
        backfillTask = nil
        let demo = DemoCoreClient()
        self.coreClient = demo
        self.isDemoMode = true
        self.inboxVM = InboxViewModel(coreClient: demo)
        self.searchVM = SearchViewModel(coreClient: demo)
        self.rulesVM = RulesViewModel(coreClient: demo)
        self.composeVM = ComposeViewModel(coreClient: demo, draftStorage: draftStorage)
        await inboxVM.loadInitial()
        await rulesVM.loadRules()
        NotificationService.shared.updateDockBadge(unreadCount: inboxVM.unreadTotalCount)
        startEventLoop()
        inboxVM.toastMessage = "已加载示例数据（Gmail · QQ 邮箱 · Outlook）"
    }

    public func syncNow(fullSync: Bool = false, manual: Bool = true) async {
        if isDemoMode {
            await simulateIncomingMail()
        } else {
            await inboxVM.syncAllAccounts(
                keychainStore: keychainStore,
                fullSync: fullSync,
                manual: manual,
                scheduler: syncScheduler
            )
        }
    }

    public func syncSingleAccount(_ account: AccountConfig) async {
        guard !isDemoMode else {
            await simulateIncomingMail()
            return
        }
        let creds: CredentialPayload?
        if account.authKind == .oauth2Pkce, let tokens = try? keychainStore.loadOAuthTokens(accountId: account.id) {
            creds = .oauth2(
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                expiresAt: tokens.expiresAt,
                scope: tokens.scope
            )
        } else if let pwd = try? keychainStore.loadPassword(accountId: account.id) {
            creds = .password(username: account.email, secret: pwd)
        } else {
            creds = nil
        }
        guard let creds else {
            inboxVM.errorMessage = "账号 \(account.email) 缺少钥匙串凭据，请重新接入"
            return
        }
        do {
            try await coreClient.syncAccount(accountId: account.id, credentials: creds, fullSync: false)
            await inboxVM.loadInitial()
            inboxVM.toastMessage = "已同步 \(account.email)"
        } catch {
            inboxVM.errorMessage = "\(account.email) 同步失败：\(FriendlyErrorTranslator.translate(error, provider: account.provider).summary)"
        }
    }

    public func simulateIncomingMail() async {
        if !isDemoMode {
            await switchToDemoMode()
        }
        if let demo = coreClient as? DemoCoreClient {
            await demo.simulateIncomingOtpMail()
            let events = (try? await demo.pollEvents(maxEvents: 16)) ?? []
            await handleEventBatch(events)
            if let firstOtp = inboxVM.messages.first,
               let ext = inboxVM.extractionsByMessageId[firstOtp.id],
               case let .otp(otp) = ext.data {
                inboxVM.toastMessage = "⚡ 后台主动收信：已提取验证码 \(otp.code)"
                await NotificationService.shared.notifyOtpDetected(
                    code: otp.code,
                    serviceName: otp.serviceName,
                    messageId: firstOtp.id
                )
            }
        }
    }

    public func restartBackgroundSyncLoop() {
        syncScheduler.stop()
        guard !isDemoMode, !CommandLine.arguments.contains("--capture-ui") else { return }
        syncScheduler.start { [weak self] in
            guard let self, !self.inboxVM.accounts.isEmpty else { return }
            await self.inboxVM.syncAllAccounts(
                keychainStore: self.keychainStore,
                fullSync: false,
                manual: false,
                scheduler: self.syncScheduler
            )
        }
    }

    public func toggleScheduledSyncPause() {
        if syncScheduler.isPaused {
            syncScheduler.resume()
        } else {
            syncScheduler.pause()
        }
    }

    public func compactStorageAndRefresh(reextractSmartData: Bool = true) async {
        guard !isCompactingStorage else { return }
        isCompactingStorage = true
        defer { isCompactingStorage = false }
        AppLogger.record(category: "sync", "Starting storage compaction (reextract=\(reextractSmartData))")
        do {
            let res = try await coreClient.compactStorage(reextractSmartData: reextractSmartData)
            await inboxVM.loadInitial(preservingError: true)
            let savedStr = ByteCountFormatter.string(fromByteCount: Int64(res.reclaimedBytes), countStyle: .file)
            let summary: String
            if reextractSmartData && res.purgedExtractions > 0 {
                summary = "已回收 \(savedStr)，清理 \(res.purgedExtractions) 条误提取记录"
            } else {
                summary = "已完成存储压缩，回收 \(savedStr)"
            }
            lastCompactSummary = summary
            inboxVM.toastMessage = summary
            AppLogger.record(category: "sync", "Compaction finished: reclaimed=\(res.reclaimedBytes)B purged=\(res.purgedExtractions)")
        } catch {
            let msg = FriendlyErrorTranslator.translate(error).summary
            inboxVM.errorMessage = "存储优化失败：\(msg)"
            AppLogger.record(category: "sync", level: "ERROR", "Compaction failed: \(error.localizedDescription)")
        }
    }

    private func installWakeAndNetworkMonitors() {
        guard !CommandLine.arguments.contains("--capture-ui") else { return }
        if sleepObserver == nil {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.willSleepNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    AppLogger.record(category: "sync", "System entering sleep: stopping IMAP IDLE watchers")
                    await self.stopAllIdleWatchers()
                }
            }
        }
        if wakeObserver == nil {
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    AppLogger.record(category: "sync", "System woke from sleep: scheduling reconnect sync")
                    self?.scheduleReconnectSync()
                }
            }
        }
        if pathMonitor == nil {
            pathMonitor = Self.createPathMonitor(target: self)
        }
    }

    nonisolated private static func createPathMonitor(target: AppController) -> NWPathMonitor {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak target] path in
            let available = (path.status == .satisfied)
            Task { @MainActor [weak target] in
                target?.handleNetworkReachabilityChange(available)
            }
        }
        monitor.start(queue: DispatchQueue(label: "com.aethermail.netmonitor"))
        return monitor
    }

    private func handleNetworkReachabilityChange(_ available: Bool) {
        let wasOffline = !syncScheduler.isNetworkAvailable
        syncScheduler.setNetworkAvailable(available)
        if available && (wasOffline || syncScheduler.lastSyncAt == nil) {
            scheduleReconnectSync()
        }
    }

    private func loadCredentials(for account: AccountConfig) -> CredentialPayload? {
        if account.authKind == .oauth2Pkce,
           let tokens = try? keychainStore.loadOAuthTokens(accountId: account.id) {
            return .oauth2(
                accessToken: tokens.accessToken,
                refreshToken: tokens.refreshToken,
                expiresAt: tokens.expiresAt,
                scope: tokens.scope
            )
        } else if let pwd = try? keychainStore.loadPassword(accountId: account.id) {
            return .password(username: account.email, secret: pwd)
        }
        return nil
    }

    public func startIdleWatchersIfEnabled() async {
        guard !isDemoMode, !CommandLine.arguments.contains("--capture-ui") else { return }
        if !idlePushEnabled {
            await stopAllIdleWatchers()
            return
        }
        for acc in inboxVM.accounts where acc.syncEnabled {
            if let creds = loadCredentials(for: acc) {
                try? await coreClient.startIdleWatch(accountId: acc.id, credentials: creds)
            }
        }
    }

    public func stopAllIdleWatchers() async {
        for acc in inboxVM.accounts {
            try? await coreClient.stopIdleWatch(accountId: acc.id)
        }
    }

    public func toggleBackfillPause() {
        inboxVM.isBackfillPaused.toggle()
        if inboxVM.isBackfillPaused {
            backfillTask?.cancel()
            backfillTask = nil
            inboxVM.isBackfillingHistory = false
        } else {
            startBackgroundBackfillLoop()
        }
    }

    public func startBackgroundBackfillLoop(forceRestart: Bool = false) {
        guard !isDemoMode, !CommandLine.arguments.contains("--capture-ui") else { return }
        if inboxVM.isBackfillPaused && !forceRestart { return }
        if forceRestart {
            inboxVM.isBackfillPaused = false
            backfillTask?.cancel()
            backfillTask = nil
            inboxVM.isBackfillingHistory = false
        }
        guard backfillTask == nil else { return }
        let eligible = inboxVM.accounts.filter(\.syncEnabled)
        guard !eligible.isEmpty else { return }

        inboxVM.isBackfillingHistory = true
        inboxVM.hasMoreHistoryToBackfill = true
        let daysOpt: UInt32? = historySyncDays > 0 ? UInt32(historySyncDays) : nil

        backfillTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                Task { @MainActor [weak self] in
                    self?.inboxVM.isBackfillingHistory = false
                    self?.backfillTask = nil
                }
            }

            var beforeUids: [String: UInt32] = [:]
            var pageTokens: [String: String] = [:]
            var completedAccounts: Set<String> = []

            while !Task.isCancelled && !self.inboxVM.isBackfillPaused {
                let currentAccounts = self.inboxVM.accounts.filter { $0.syncEnabled && !completedAccounts.contains($0.id) }
                if currentAccounts.isEmpty {
                    self.inboxVM.hasMoreHistoryToBackfill = false
                    break
                }

                var madeProgress = false
                for acc in currentAccounts {
                    if Task.isCancelled || self.inboxVM.isBackfillPaused { break }
                    guard let creds = self.loadCredentials(for: acc) else {
                        completedAccounts.insert(acc.id)
                        continue
                    }

                    do {
                        let res = try await self.coreClient.backfillHistory(
                            accountId: acc.id,
                            credentials: creds,
                            beforeUid: beforeUids[acc.id],
                            pageToken: pageTokens[acc.id],
                            batchLimit: 50,
                            historyDays: daysOpt
                        )
                        if res.fetchedCount > 0 {
                            self.inboxVM.backfillFetchedTotal += Int(res.fetchedCount)
                            madeProgress = true
                        }
                        if let hint = res.totalRemoteHint {
                            self.inboxVM.backfillTotalHint = max(self.inboxVM.backfillTotalHint ?? 0, Int(hint))
                        }
                        if let oldest = res.oldestUid {
                            beforeUids[acc.id] = oldest
                        }
                        if let nextTok = res.nextPageToken, !nextTok.isEmpty {
                            pageTokens[acc.id] = nextTok
                        }
                        if !res.hasMore || res.fetchedCount == 0 {
                            completedAccounts.insert(acc.id)
                        }
                    } catch {
                        completedAccounts.insert(acc.id)
                    }

                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }

                if madeProgress {
                    await self.inboxVM.loadInitial(preservingError: true)
                }
                if completedAccounts.count >= self.inboxVM.accounts.filter(\.syncEnabled).count {
                    self.inboxVM.hasMoreHistoryToBackfill = false
                    break
                }
            }
        }
    }

    private func scheduleReconnectSync() {
        guard !isDemoMode, !inboxVM.accounts.isEmpty else { return }
        wakeReconnectTask?.cancel()
        wakeReconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard let self, !Task.isCancelled else { return }
            for acc in self.inboxVM.accounts where acc.syncEnabled {
                if let creds = self.loadCredentials(for: acc) {
                    _ = try? await self.coreClient.flushPendingMutations(accountId: acc.id, credentials: creds)
                }
            }
            await self.inboxVM.syncAllAccounts(
                keychainStore: self.keychainStore,
                fullSync: false,
                manual: false,
                scheduler: self.syncScheduler
            )
            await self.startIdleWatchersIfEnabled()
        }
    }

    private func startEventLoop() {
        eventLoopTask?.cancel()
        let stream = coreClient.eventBatchStream(pollIntervalNanoseconds: 5_000_000_000)
        eventLoopTask = Task { [weak self] in
            for await events in stream {
                guard let self, !Task.isCancelled else { break }
                await self.handleEventBatch(events)
            }
        }
    }

    private func handleEventBatch(_ events: [CoreEvent]) async {
        let existingIds = Set(inboxVM.messages.map(\.id))
        await inboxVM.handleCoreEventBatch(events)
        for event in events {
            rulesVM.handleCoreEvent(event)
        }
        NotificationService.shared.updateDockBadge(unreadCount: inboxVM.unreadTotalCount)

        for event in events {
            if case let .messagesChanged(accountId, _, messageIds) = event,
               hasCompletedInitialSync,
               !CommandLine.arguments.contains("--capture-ui") {
                let accName = inboxVM.accounts.first(where: { $0.id == accountId })?.displayName
                let freshUnread = inboxVM.messages.filter { msg in
                    !msg.isRead && !existingIds.contains(msg.id) && messageIds.contains(msg.id)
                }
                var deliverableNormal: [MessageSummary] = []
                for msg in freshUnread {
                    let decision = pushPrefs.evaluateNotification(
                        accountId: msg.accountId,
                        senderEmail: msg.from.address,
                        threadId: msg.threadId,
                        isOtp: msg.category == .otp
                    )
                    guard case let .deliver(_, isVip) = decision else { continue }
                    if isVip {
                        let sender = msg.from.name?.isEmpty == false ? (msg.from.name ?? msg.from.address) : msg.from.address
                        await NotificationService.shared.notifyNewMessage(
                            from: sender,
                            subject: msg.subject,
                            snippet: msg.snippet,
                            accountName: accName,
                            messageId: msg.id,
                            isVip: true
                        )
                    } else {
                        deliverableNormal.append(msg)
                    }
                }
                if deliverableNormal.count >= 4, let first = deliverableNormal.first {
                    let senders = deliverableNormal.map { $0.from.name?.isEmpty == false ? ($0.from.name ?? $0.from.address) : $0.from.address }
                    await NotificationService.shared.notifyBatchSummary(
                        count: deliverableNormal.count,
                        senders: senders,
                        firstMessageId: first.id
                    )
                } else {
                    for msg in deliverableNormal {
                        let sender = msg.from.name?.isEmpty == false ? (msg.from.name ?? msg.from.address) : msg.from.address
                        await NotificationService.shared.notifyNewMessage(
                            from: sender,
                            subject: msg.subject,
                            snippet: msg.snippet,
                            accountName: accName,
                            messageId: msg.id,
                            isVip: false
                        )
                    }
                }
            } else if case .syncCompleted = event {
                hasCompletedInitialSync = true
            }

            if case let .oauthTokensRefreshed(accountId, accessToken, refreshToken, expiresAt, scope) = event {
                let existing = try? keychainStore.loadOAuthTokens(accountId: accountId)
                let updated = OAuthTokens(
                    accessToken: accessToken,
                    refreshToken: refreshToken ?? existing?.refreshToken,
                    expiresAt: expiresAt ?? existing?.expiresAt,
                    scope: scope ?? existing?.scope
                )
                try? keychainStore.saveOAuthTokens(updated, accountId: accountId)
            }

            if case let .extractionDetected(messageId, extraction) = event,
               case let .otp(otp) = extraction.data,
               hasCompletedInitialSync,
               !CommandLine.arguments.contains("--capture-ui") {
                let matchingMsg = inboxVM.messages.first(where: { $0.id == messageId })
                let isRecentUnread = matchingMsg.map { !$0.isRead && Date().timeIntervalSince($0.receivedAt) < 1800 } ?? true
                let decision = pushPrefs.evaluateNotification(
                    accountId: matchingMsg?.accountId ?? "",
                    senderEmail: matchingMsg?.from.address ?? "",
                    threadId: matchingMsg?.threadId,
                    isOtp: true
                )
                if isRecentUnread, case .deliver = decision {
                    await NotificationService.shared.notifyOtpDetected(
                        code: otp.code,
                        serviceName: otp.serviceName,
                        messageId: messageId
                    )
                }
            }
        }
    }
}

struct RootContentView: View {
    @Bindable var controller: AppController
    @State private var keyMonitor: Any?

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topUnifiedToolbar
                HairlineDivider()

                HSplitView {
                    SidebarPaneView(
                        inboxVM: controller.inboxVM,
                        rulesVM: controller.rulesVM,
                        avatarService: controller.avatarService,
                        onOpenAddAccount: { controller.showAddAccountModal = true },
                        onSyncAccount: { acc in Task { await controller.syncSingleAccount(acc) } },
                        onRenameAccount: { acc, newName in
                            Task {
                                await controller.inboxVM.renameAccount(id: acc.id, newName: newName)
                                controller.scheduleICloudBackupIfEnabled()
                            }
                        },
                        onDeleteAccount: { acc in
                            Task {
                                try? await controller.coreClient.stopIdleWatch(accountId: acc.id)
                                await controller.inboxVM.deleteAccount(
                                    id: acc.id,
                                    keychainStore: controller.keychainStore,
                                    avatarService: controller.avatarService
                                )
                                NotificationService.shared.updateDockBadge(unreadCount: controller.inboxVM.unreadTotalCount)
                                controller.scheduleICloudBackupIfEnabled()
                            }
                        },
                        onToggleBackfillPause: { controller.toggleBackfillPause() },
                        onTriggerBackfill: { controller.startBackgroundBackfillLoop(forceRestart: true) },
                        scheduledSends: controller.pendingScheduledSends,
                        onSendScheduledNow: { id in Task { await controller.sendScheduledItemNow(id: id) } },
                        onCancelScheduledToDraft: { id in controller.cancelScheduledSendToDraft(id: id) }
                    )
                    .frame(minWidth: 196, idealWidth: 216, maxWidth: 260)

                    if controller.inboxVM.selectedView == .rules {
                        RulesWorkspaceView(rulesVM: controller.rulesVM) {
                            await controller.inboxVM.loadInitial()
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        MailListPaneView(
                            inboxVM: controller.inboxVM,
                            pushPrefs: controller.pushPrefs,
                            isCompactDensity: controller.listDensity == .compact,
                            onPreferencesChanged: { controller.scheduleICloudBackupIfEnabled() },
                            onReplyMessage: { msgId in
                                Task {
                                    await controller.inboxVM.selectMessage(id: msgId)
                                    if let detail = controller.inboxVM.selectedMessageDetail {
                                        controller.composeVM.openReply(to: detail, accounts: controller.inboxVM.accounts)
                                    }
                                }
                            },
                            onReplyAllMessage: { msgId in
                                Task {
                                    await controller.inboxVM.selectMessage(id: msgId)
                                    if let detail = controller.inboxVM.selectedMessageDetail {
                                        controller.composeVM.openReplyAll(to: detail, accounts: controller.inboxVM.accounts)
                                    }
                                }
                            },
                            onForwardMessage: { msgId in
                                Task {
                                    await controller.inboxVM.selectMessage(id: msgId)
                                    if let detail = controller.inboxVM.selectedMessageDetail {
                                        controller.composeVM.openForward(original: detail, accounts: controller.inboxVM.accounts)
                                    }
                                }
                            }
                        )
                        .frame(minWidth: 290, idealWidth: 335, maxWidth: 420)

                        ReadingPaneView(
                            inboxVM: controller.inboxVM,
                            coreClient: controller.coreClient,
                            keychainStore: controller.keychainStore,
                            sanitizer: controller.sanitizer,
                            pushPrefs: controller.pushPrefs,
                            onPreferencesChanged: { controller.scheduleICloudBackupIfEnabled() },
                            onReply: { detail in
                                controller.composeVM.openReply(to: detail, accounts: controller.inboxVM.accounts)
                            },
                            onReplyAll: { detail in
                                controller.composeVM.openReplyAll(to: detail, accounts: controller.inboxVM.accounts)
                            },
                            onForward: { detail in
                                controller.composeVM.openForward(original: detail, accounts: controller.inboxVM.accounts)
                            },
                            onOpenAddAccount: { controller.showAddAccountModal = true },
                            onLoadDemoData: { Task { await controller.switchToDemoMode() } },
                            readingZoomScale: controller.readingZoomScale,
                            onZoomIn: { controller.zoomInReading() },
                            onZoomOut: { controller.zoomOutReading() },
                            onZoomReset: { controller.resetReadingZoom() },
                            showFindBar: $controller.showInMailFindBar
                        )
                        .frame(minWidth: 420, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }

            if controller.searchVM.isPresented {
                SearchModalView(
                    searchVM: controller.searchVM,
                    accounts: controller.inboxVM.accounts
                ) { messageId in
                    await controller.inboxVM.jumpToMessage(id: messageId)
                }
            }

            if controller.showAddAccountModal {
                ModalBackdrop(onDismiss: { controller.showAddAccountModal = false }) {
                    AddAccountModalView(
                        isPresented: $controller.showAddAccountModal,
                        coreClient: controller.coreClient,
                        keychainStore: controller.keychainStore,
                        avatarService: controller.avatarService,
                        existingAccounts: controller.inboxVM.accounts,
                        iCloudSync: controller.iCloudSync,
                        onRestoreFromICloud: { secretInput in
                            let err = await controller.restoreConfigFromICloud(passphraseOrRecoveryKey: secretInput)
                            if err == nil {
                                await controller.startIdleWatchersIfEnabled()
                                controller.startBackgroundBackfillLoop(forceRestart: true)
                                Task { await controller.syncNow() }
                            }
                            return err
                        },
                        onAccountAdded: {
                            await NotificationService.shared.requestAuthorization()
                            await controller.inboxVM.loadInitial()
                            NotificationService.shared.updateDockBadge(unreadCount: controller.inboxVM.unreadTotalCount)
                            await controller.startIdleWatchersIfEnabled()
                            controller.startBackgroundBackfillLoop(forceRestart: true)
                            controller.scheduleICloudBackupIfEnabled()
                        },
                        onLoadDemoData: {
                            Task {
                                await controller.switchToDemoMode()
                                controller.showAddAccountModal = false
                            }
                        }
                    )
                }
            }

            if controller.composeVM.isPresented {
                ModalBackdrop(onDismiss: { controller.composeVM.closeAndPreserveDraftIfNeeded() }) {
                    ComposeModalView(
                        composeVM: controller.composeVM,
                        keychainStore: controller.keychainStore,
                        onScheduleSend: { msg, targetDate in
                            controller.scheduleOutboundEmail(msg, at: targetDate)
                        }
                    )
                }
            }

            if controller.updater.isPresented {
                ModalBackdrop(onDismiss: { controller.updater.isPresented = false }) {
                    UpdateModalView(updater: controller.updater)
                }
            }

            if controller.showShortcutsModal {
                ModalBackdrop(onDismiss: { controller.showShortcutsModal = false }) {
                    KeyboardShortcutsModalView(onClose: { controller.showShortcutsModal = false })
                }
            }

            floatingToasts
        }
        .preferredColorScheme(controller.appearanceMode.colorScheme)
        .frame(minWidth: 1020, minHeight: 660)
        .task {
            await controller.bootstrap()
            await runAutomatedScreenshotCaptureIfRequested()
        }
        .onAppear { installKeyboardMonitor() }
        .onDisappear { removeKeyboardMonitor() }
    }

    private var hasUpdateAvailable: Bool {
        if case .available = controller.updater.state { return true }
        if case .readyToInstall = controller.updater.state { return true }
        return false
    }

    private var topUnifiedToolbar: some View {
        HStack(spacing: 12) {
            if controller.isDemoMode {
                Text("演示")
                    .font(.caption2.weight(.medium))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(AetherPalette.subtleSurface, in: Capsule())
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)

            Button {
                controller.searchVM.open()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                    Text("搜索邮件…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Text("⌘K")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 11)
                .frame(maxWidth: 340, minHeight: 28)
                .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous)
                        .stroke(AetherPalette.hairline, lineWidth: 0.5)
                )
                .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: .command)

            Spacer(minLength: 8)

            HStack(spacing: 8) {
                if hasUpdateAvailable {
                    Button {
                        controller.updater.isPresented = true
                    } label: {
                        HStack(spacing: 5) {
                            Circle().fill(.orange).frame(width: 6, height: 6)
                            Text("新版本")
                                .font(.caption.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .aetherGlassCapsule(tint: .orange)
                    }
                    .buttonStyle(.plain)
                    .help("发现新版本，点击查看更新")
                }

                Button {
                    Task { await controller.syncNow() }
                } label: {
                    Group {
                        if controller.inboxVM.isSyncing {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 28, height: 26)
                    .contentShape(RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(controller.inboxVM.isSyncing)
                .help(controller.isDemoMode ? "模拟收取新邮件" : "同步全部邮箱 (⌥⌘R)")

                Button {
                    NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous))
                }
                .buttonStyle(.plain)
                .help("偏好设置 (⌘,)")

                Button {
                    Task {
                        await controller.composeVM.openRestoringDraft(accounts: controller.inboxVM.accounts)
                    }
                } label: {
                    Label("写邮件", systemImage: "square.and.pencil")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .keyboardShortcut("n", modifiers: .command)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var floatingToasts: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if controller.composeVM.isPendingUndoSend {
                HStack(spacing: 12) {
                    ProgressView()
                        .controlSize(.small)
                    Text("邮件正在发送队列中（\(controller.composeVM.undoRemainingSeconds) 秒内可撤回）")
                        .font(.caption.weight(.medium))
                    Button("立即撤回") {
                        controller.composeVM.cancelUndoSend()
                        controller.composeVM.isPresented = true
                        controller.inboxVM.toastMessage = "已撤回发送并恢复草稿"
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .aetherFloatingGlass(cornerRadius: AetherRadius.md)
                .shadow(color: .black.opacity(0.18), radius: 12, y: 4)
            }

            if let errorToast = controller.inboxVM.errorMessage ?? controller.rulesVM.errorMessage ?? controller.composeVM.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(errorToast)
                        .font(.caption.weight(.medium))
                        .lineLimit(2)
                    Button {
                        controller.inboxVM.errorMessage = nil
                        controller.rulesVM.errorMessage = nil
                        controller.composeVM.errorMessage = nil
                    } label: {
                        Text("✕")
                            .padding(4)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .aetherFloatingGlass(cornerRadius: AetherRadius.md)
                .overlay(RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous).stroke(Color.orange.opacity(0.35), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.16), radius: 10, y: 4)
            }

            if let toast = controller.inboxVM.toastMessage ?? controller.rulesVM.toastMessage {
                let canUndo = controller.inboxVM.pendingUndoAction != nil && controller.inboxVM.toastMessage == toast
                HStack(spacing: 10) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text(toast)
                        .font(.caption.weight(.medium))
                    if canUndo {
                        Button("撤销") {
                            Task { await controller.inboxVM.undoLastAction() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .aetherFloatingGlass(cornerRadius: AetherRadius.md)
                .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
                .task(id: toast) {
                    let delay: UInt64 = canUndo ? 5_000_000_000 : 2_600_000_000
                    try? await Task.sleep(nanoseconds: delay)
                    if controller.inboxVM.toastMessage == toast {
                        controller.inboxVM.toastMessage = nil
                    }
                    if controller.rulesVM.toastMessage == toast {
                        controller.rulesVM.toastMessage = nil
                    }
                }
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
    }

    private func installKeyboardMonitor() {
        removeKeyboardMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                if controller.searchVM.isPresented {
                    controller.searchVM.close()
                    return nil
                }
                if controller.showAddAccountModal {
                    controller.showAddAccountModal = false
                    return nil
                }
                if controller.composeVM.isPresented {
                    controller.composeVM.closeAndPreserveDraftIfNeeded()
                    return nil
                }
                if controller.updater.isPresented {
                    controller.updater.isPresented = false
                    return nil
                }
                if controller.showShortcutsModal {
                    controller.showShortcutsModal = false
                    return nil
                }
                if controller.showInMailFindBar {
                    controller.showInMailFindBar = false
                    return nil
                }
                if controller.inboxVM.selectedMessageIds.count > 1 {
                    controller.inboxVM.clearMultiSelection()
                    return nil
                }
                return event
            }

            if controller.searchVM.isPresented || controller.composeVM.isPresented || controller.showAddAccountModal || controller.updater.isPresented || controller.showShortcutsModal {
                return event
            }
            if controller.inboxVM.selectedView == .rules {
                return event
            }

            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let isTypingInText = (NSApp.keyWindow?.firstResponder).map { $0 is NSTextView || $0 is NSTextField } ?? false

            if flags == .command {
                let key = event.charactersIgnoringModifiers?.lowercased()
                if key == "r", let detail = controller.inboxVM.selectedMessageDetail {
                    controller.composeVM.openReply(to: detail, accounts: controller.inboxVM.accounts)
                    return nil
                }
                if key == "f", controller.inboxVM.selectedMessageDetail != nil {
                    controller.showInMailFindBar = true
                    return nil
                }
                if key == "z", !isTypingInText, controller.inboxVM.pendingUndoAction != nil {
                    Task { await controller.inboxVM.undoLastAction() }
                    return nil
                }
                if key == "a", !isTypingInText {
                    controller.inboxVM.selectAllFiltered()
                    return nil
                }
                if key == "=" || key == "+" {
                    controller.zoomInReading()
                    return nil
                }
                if key == "-" {
                    controller.zoomOutReading()
                    return nil
                }
                if key == "0" {
                    controller.resetReadingZoom()
                    return nil
                }
                if key == "/" {
                    controller.showShortcutsModal = true
                    return nil
                }
                if (event.keyCode == 51 || event.keyCode == 117), !isTypingInText {
                    Task { await controller.inboxVM.moveSelectedToTrash() }
                    return nil
                }
                return event
            }
            if flags == [.command, .shift] {
                if event.charactersIgnoringModifiers?.lowercased() == "r",
                   let detail = controller.inboxVM.selectedMessageDetail {
                    controller.composeVM.openReplyAll(to: detail, accounts: controller.inboxVM.accounts)
                    return nil
                }
                return event
            }

            guard !isTypingInText else { return event }
            if event.characters == "?" {
                controller.showShortcutsModal = true
                return nil
            }
            guard flags.isEmpty else { return event }

            if event.keyCode == 125 {
                controller.inboxVM.moveSelectionNext()
                return nil
            }
            if event.keyCode == 126 {
                controller.inboxVM.moveSelectionPrevious()
                return nil
            }

            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j":
                controller.inboxVM.moveSelectionNext()
                return nil
            case "k":
                controller.inboxVM.moveSelectionPrevious()
                return nil
            case "e":
                Task { await controller.inboxVM.archiveSelected() }
                return nil
            case "r":
                if let detail = controller.inboxVM.selectedMessageDetail {
                    controller.composeVM.openReply(to: detail, accounts: controller.inboxVM.accounts)
                    return nil
                }
                return event
            default:
                return event
            }
        }
    }

    private func removeKeyboardMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }

    private func runAutomatedScreenshotCaptureIfRequested() async {
        let args = CommandLine.arguments
        guard let flagIdx = args.firstIndex(of: "--capture-ui"),
              flagIdx + 1 < args.count else {
            return
        }
        let outputDir = URL(fileURLWithPath: args[flagIdx + 1], isDirectory: true)
        try? FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

        try? await Task.sleep(nanoseconds: 1_500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_01_inbox.png"))

        controller.searchVM.open()
        controller.searchVM.query = "发票"
        await controller.searchVM.executeSearchNow()
        try? await Task.sleep(nanoseconds: 500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_02_search.png"))
        controller.searchVM.close()

        await controller.inboxVM.selectView(.rules)
        try? await Task.sleep(nanoseconds: 500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_03_rules.png"))

        await controller.inboxVM.selectView(.unified)
        controller.showAddAccountModal = true
        try? await Task.sleep(nanoseconds: 500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_04_add_account.png"))
        controller.showAddAccountModal = false

        controller.updater.state = .available(AppcastManifest(
            version: "2.4.1",
            build: 19,
            releaseDate: "2027-01-08T12:00:00Z",
            notesMarkdown: "- 新增邮件定时发送（Scheduled Send）与到期后台自动投递，支持取消转回草稿或立即发送\n- 新增自定义快捷回复模板库（同步接入 iCloud 加密保险库）以及账号页一键健康体检面板",
            downloadUrl: "https://github.com/bcblr1993/AetherMail/releases/download/v2.4.1/AetherMail-2.4.1-arm64.zip",
            sha256: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            sizeBytes: 18_100_000,
            minMacos: "15.0"
        ))
        controller.updater.isPresented = true
        try? await Task.sleep(nanoseconds: 500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_05_updater.png"))
        controller.updater.isPresented = false

        await controller.inboxVM.selectMessage(id: "m7")
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        captureMainWindow(to: outputDir.appendingPathComponent("shot_06_long_mail.png"))

        try? await Task.sleep(nanoseconds: 200_000_000)
        NSApplication.shared.terminate(nil)
        exit(0)
    }

    private func captureMainWindow(to url: URL) {
        autoreleasepool {
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width >= 800 }),
                  let view = window.contentView?.superview ?? window.contentView else {
                return
            }
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            guard let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return }
            view.cacheDisplay(in: bounds, to: rep)
            if let pngData = rep.representation(using: .png, properties: [:]) {
                try? pngData.write(to: url)
            }
        }
    }
}

struct MenuBarHelperView: View {
    let controller: AppController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let unreadCount = controller.inboxVM.unreadTotalCount
        let latestOtp: OtpExtraction? = {
            let activeIds = Set(controller.inboxVM.messages.filter { msg in
                let f = msg.folderId.lowercased()
                return !f.contains("trash") && !f.contains("spam")
            }.map(\.id))
            let latestMsg = controller.inboxVM.messages
                .filter { $0.category == .otp && activeIds.contains($0.id) }
                .max(by: { $0.receivedAt < $1.receivedAt })
            if let latestMsg,
               let ext = controller.inboxVM.extractionsByMessageId[latestMsg.id],
               case let .otp(otp) = ext.data {
                return otp
            }
            return controller.inboxVM.extractionsByMessageId.values
                .filter { activeIds.isEmpty || activeIds.contains($0.messageId) }
                .sorted(by: { $0.extractedAt > $1.extractedAt })
                .compactMap { ext -> OtpExtraction? in
                    if case let .otp(otp) = ext.data { return otp }
                    return nil
                }.first
        }()

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("AetherMail 后台收信助手")
                    .font(.headline)
                Spacer()
                if controller.launchAtLogin.isEnabled {
                    Text("开机自启")
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                        .foregroundStyle(.green)
                }
            }
            Text("未读邮件：\(unreadCount) 封 · \(scheduledStatusText)")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let lastSync = controller.syncScheduler.lastSyncAt {
                Text("上次同步：\(lastSync.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            if let latestOtp {
                Divider()
                Button("复制最新验证码：\(latestOtp.code)") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(latestOtp.code, forType: .string)
                }
            }

            let recentUnread = controller.inboxVM.messages
                .filter { msg in
                    let f = msg.folderId.lowercased()
                    return !msg.isRead && !f.contains("trash") && !f.contains("spam") && !f.contains("sent")
                }
                .prefix(3)
            if !recentUnread.isEmpty {
                Divider()
                Text("最近未读")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.tertiary)
                ForEach(Array(recentUnread)) { msg in
                    HStack(spacing: 6) {
                        Button {
                            NSApp.activate(ignoringOtherApps: true)
                            openWindow(id: "main")
                            Task { await controller.inboxVM.jumpToMessage(id: msg.id) }
                        } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(msg.from.name ?? msg.from.address)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                                Text(msg.subject)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Button {
                            Task {
                                await controller.inboxVM.toggleRead(messageId: msg.id)
                                NotificationService.shared.updateDockBadge(unreadCount: controller.inboxVM.unreadTotalCount)
                            }
                        } label: {
                            Image(systemName: "checkmark.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("标为已读")
                    }
                }
            }

            Divider()

            Toggle("临时免打扰（仅验证码/VIP 穿透）", isOn: Binding(
                get: { controller.pushPrefs.manualTemporaryDND },
                set: { controller.pushPrefs.manualTemporaryDND = $0 }
            ))
            .font(.caption)

            Button("打开主窗口") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
            }
            Button(controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing ? "正在后台同步…" : "立即同步全部邮箱") {
                Task { await controller.syncNow() }
            }
            .disabled(controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing)

            if controller.syncIntervalSeconds > 0 {
                Button(controller.syncScheduler.isPaused ? "恢复定时收信" : "暂停定时收信") {
                    controller.toggleScheduledSyncPause()
                }
            }
            Button("偏好设置…") {
                NSApp.activate(ignoringOtherApps: true)
                NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
            }
            Button("检查更新…") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                Task { await controller.updater.checkForUpdates(userInitiated: true) }
            }
            Button("写邮件") {
                NSApp.activate(ignoringOtherApps: true)
                openWindow(id: "main")
                Task {
                    await controller.composeVM.openRestoringDraft(accounts: controller.inboxVM.accounts)
                }
            }
            Divider()
            Button("退出 AetherMail") {
                NSApplication.shared.terminate(nil)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private var scheduledStatusText: String {
        if controller.syncScheduler.isSyncing || controller.inboxVM.isSyncing {
            return "正在后台同步…"
        }
        if !controller.syncScheduler.isNetworkAvailable {
            return "网络离线，等待恢复"
        }
        if controller.syncScheduler.isPaused {
            return "定时收信已暂停"
        }
        let effective = controller.syncScheduler.effectiveIntervalSeconds
        guard effective > 0 else {
            return "仅手动同步"
        }
        let mins = max(1, effective / 60)
        if let next = controller.syncScheduler.nextSyncAt {
            return "每 \(mins) 分钟 · 下次 \(next.formatted(date: .omitted, time: .shortened))"
        }
        return "每 \(mins) 分钟自动收信"
    }
}
