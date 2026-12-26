import Foundation
import Network
import XCTest
@testable import AetherMail

// MARK: - Test Doubles (Isolated Host-Safe Doubles + Real Loopback Stall Server)

private final class MockLaunchAtLoginBackend: LaunchAtLoginBackend, @unchecked Sendable {
    private let lock = NSLock()
    var statusValue: LaunchAtLoginStatus = .notRegistered
    var shouldThrowOnRegister: Error?
    var shouldThrowOnUnregister: Error?
    var statusAfterRegister: LaunchAtLoginStatus = .enabled
    var registerCallCount = 0
    var unregisterCallCount = 0
    var openSettingsCallCount = 0

    var currentStatus: LaunchAtLoginStatus {
        lock.lock()
        defer { lock.unlock() }
        return statusValue
    }

    func register() throws {
        lock.lock()
        defer { lock.unlock() }
        registerCallCount += 1
        if let err = shouldThrowOnRegister {
            throw err
        }
        statusValue = statusAfterRegister
    }

    func unregister() throws {
        lock.lock()
        defer { lock.unlock() }
        unregisterCallCount += 1
        if let err = shouldThrowOnUnregister {
            throw err
        }
        statusValue = .notRegistered
    }

    func openSystemSettingsLoginItems() {
        lock.lock()
        defer { lock.unlock() }
        openSettingsCallCount += 1
    }
}

private final class DummyKeychainStore: KeychainStoreProtocol, @unchecked Sendable {
    func saveOAuthTokens(_ tokens: OAuthTokens, accountId: String) throws {}
    func loadOAuthTokens(accountId: String) throws -> OAuthTokens? {
        OAuthTokens(
            accessToken: "test-access-token",
            refreshToken: "test-refresh-token",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "https://mail.google.com/"
        )
    }
    func savePassword(_ password: String, accountId: String) throws {}
    func loadPassword(accountId: String) throws -> String? { "test-password" }
    func deleteCredential(accountId: String) throws {}
}

private final class CountingCoreClientProxy: CoreClientProtocol, @unchecked Sendable {
    private let inner: MockCoreClient
    private let lock = NSLock()
    private(set) var listMessagesCalls = 0
    private(set) var syncAccountCalls = 0

    init(inner: MockCoreClient) {
        self.inner = inner
    }

    func resetCounts() {
        lock.lock()
        listMessagesCalls = 0
        syncAccountCalls = 0
        lock.unlock()
    }

    func ping() async throws -> PingResult { try await inner.ping() }
    func listAccounts() async throws -> [AccountConfig] { try await inner.listAccounts() }
    func upsertAccount(_ account: AccountConfig) async throws -> AccountConfig { try await inner.upsertAccount(account) }
    func deleteAccount(accountId: String) async throws { try await inner.deleteAccount(accountId: accountId) }
    func listFolders(accountId: String) async throws -> [Folder] { try await inner.listFolders(accountId: accountId) }
    func listMessages(_ query: ListMessagesQuery) async throws -> MessagePage {
        lock.withLock { listMessagesCalls += 1 }
        return try await inner.listMessages(query)
    }
    func getMessage(messageId: String) async throws -> MessageDetail { try await inner.getMessage(messageId: messageId) }
    func mutateMessages(messageIds: [String], mutation: MessageMutation) async throws {
        try await inner.mutateMessages(messageIds: messageIds, mutation: mutation)
    }
    func toggleStar(messageId: String, starred: Bool) async throws {
        try await inner.toggleStar(messageId: messageId, starred: starred)
    }
    func archiveMessages(messageIds: [String], archiveFolderId: String?) async throws {
        try await inner.archiveMessages(messageIds: messageIds, archiveFolderId: archiveFolderId)
    }
    func getAttachmentBytes(attachmentId: String) async throws -> AttachmentBytesResult {
        try await inner.getAttachmentBytes(attachmentId: attachmentId)
    }
    func searchMessages(_ request: SearchRequest) async throws -> SearchResponse {
        try await inner.searchMessages(request)
    }
    func parseSearchQuery(_ query: String) async throws -> ParsedSearchQuery {
        try await inner.parseSearchQuery(query)
    }
    func listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32) async throws -> [ExtractionResult] {
        try await inner.listExtractions(accountId: accountId, kind: kind, limit: limit, offset: offset)
    }
    func listRules() async throws -> [RuleDefinition] { try await inner.listRules() }
    func saveRule(_ rule: RuleDefinition) async throws -> RuleDefinition { try await inner.saveRule(rule) }
    func deleteRule(ruleId: String) async throws { try await inner.deleteRule(ruleId: ruleId) }
    func runRuleBackfill(_ request: BackfillRequest) async throws -> BackfillResult {
        try await inner.runRuleBackfill(request)
    }
    func syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool) async throws {
        lock.withLock { syncAccountCalls += 1 }
        try await inner.syncAccount(accountId: accountId, credentials: credentials, fullSync: fullSync)
    }
    func sendMessage(_ message: ComposeMessage, credentials: CredentialPayload, localRef: String) async throws {
        try await inner.sendMessage(message, credentials: credentials, localRef: localRef)
    }
    func beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?) async throws -> OAuth2BeginResult {
        try await inner.beginOAuth2Pkce(provider: provider, clientId: clientId, redirectUri: redirectUri, authUrlOverride: authUrlOverride)
    }
    func completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?) async throws -> OAuth2TokenResult {
        try await inner.completeOAuth2Pkce(provider: provider, clientId: clientId, code: code, codeVerifier: codeVerifier, redirectUri: redirectUri, tokenUrlOverride: tokenUrlOverride)
    }
    func getStorageStats() async throws -> StorageStats { try await inner.getStorageStats() }
    func pollEvents(maxEvents: UInt32) async throws -> [CoreEvent] { try await inner.pollEvents(maxEvents: maxEvents) }
    func eventStream(pollIntervalNanoseconds: UInt64) -> AsyncStream<CoreEvent> {
        inner.eventStream(pollIntervalNanoseconds: pollIntervalNanoseconds)
    }
}

private final class OnceReadyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let cont: CheckedContinuation<UInt16, Error>

    init(_ cont: CheckedContinuation<UInt16, Error>) {
        self.cont = cont
    }

    func resolve(_ result: Result<UInt16, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        cont.resume(with: result)
    }
}

private final class SlowStallingLoopbackServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aethermail.test.slowserver")
    let port: UInt16

    private let lock = NSLock()
    private var activeConnections: [NWConnection] = []
    private(set) var acceptedCount = 0
    private var firstConnContinuation: CheckedContinuation<Void, Never>?

    init() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener
        let q = self.queue
        let boundPort = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let box = OnceReadyBox(cont)
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue {
                    box.resolve(.success(p))
                } else if case let .failed(err) = state {
                    box.resolve(.failure(err))
                }
            }
            listener.newConnectionHandler = { _ in }
            listener.start(queue: q)
        }
        self.port = boundPort
        listener.newConnectionHandler = { [weak self] conn in
            self?.acceptAndStall(conn)
        }
    }

    private func acceptAndStall(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] _, _, _, _ in
            guard let self else { return }
            let cont = self.recordAccepted(conn)
            cont?.resume()
            // Intentionally hold socket open without sending HTTP response to simulate a stalled mail server
        }
    }

    private func recordAccepted(_ conn: NWConnection) -> CheckedContinuation<Void, Never>? {
        lock.lock()
        defer { lock.unlock() }
        acceptedCount += 1
        activeConnections.append(conn)
        let cont = firstConnContinuation
        firstConnContinuation = nil
        return cont
    }

    private func installFirstWaiter(_ cont: CheckedContinuation<Void, Never>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if acceptedCount > 0 {
            return true
        }
        firstConnContinuation = cont
        return false
    }

    func waitForFirstAcceptedRequest() async {
        let already = lock.withLock { acceptedCount > 0 }
        if already { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            if self.installFirstWaiter(cont) {
                cont.resume()
            }
        }
    }

    func stop() {
        lock.lock()
        let conns = activeConnections
        activeConnections.removeAll()
        let cont = firstConnContinuation
        firstConnContinuation = nil
        lock.unlock()
        cont?.resume()
        for c in conns {
            c.cancel()
        }
        listener.cancel()
    }
}

// MARK: - Tests

final class LaunchAndScheduledSyncTests: XCTestCase {
    private func makeIsolatedDefaults() -> (defaults: UserDefaults, suiteName: String) {
        let suite = "com.aethermail.tests.launchsync.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @MainActor
    func testLaunchAtLoginServiceRegisterUnregisterApprovalAndPreferences() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let backend = MockLaunchAtLoginBackend()
        let service = LaunchAtLoginService(backend: backend, userDefaults: defaults)

        XCTAssertEqual(service.status, .notRegistered)
        XCTAssertFalse(service.isEnabled)
        XCTAssertTrue(service.launchSilentlyAtLogin)
        XCTAssertTrue(service.keepRunningInMenuBarOnClose)

        XCTAssertTrue(service.setEnabled(true))
        XCTAssertEqual(backend.registerCallCount, 1)
        XCTAssertEqual(service.status, .enabled)
        XCTAssertTrue(service.isEnabled)
        XCTAssertNil(service.lastErrorMessage)

        XCTAssertTrue(service.setEnabled(false))
        XCTAssertEqual(backend.unregisterCallCount, 1)
        XCTAssertEqual(service.status, .notRegistered)
        XCTAssertFalse(service.isEnabled)

        backend.statusAfterRegister = .requiresApproval
        XCTAssertTrue(service.setEnabled(true))
        XCTAssertEqual(service.status, .requiresApproval)
        XCTAssertFalse(service.isEnabled)
        XCTAssertTrue(service.lastErrorMessage?.contains("登录项") == true)

        service.openSystemSettings()
        XCTAssertEqual(backend.openSettingsCallCount, 1)

        backend.shouldThrowOnRegister = NSError(domain: "LaunchTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Operation not permitted"])
        XCTAssertFalse(service.setEnabled(true))
        XCTAssertTrue(service.lastErrorMessage?.contains("设置开机启动失败") == true)

        service.launchSilentlyAtLogin = false
        service.keepRunningInMenuBarOnClose = false
        let reloaded = LaunchAtLoginService(backend: backend, userDefaults: defaults)
        XCTAssertFalse(reloaded.launchSilentlyAtLogin)
        XCTAssertFalse(reloaded.keepRunningInMenuBarOnClose)

        XCTAssertTrue(LaunchAtLoginService.wasLaunchedAsLoginItem(arguments: ["AetherMail", "--background"]))
        XCTAssertFalse(LaunchAtLoginService.wasLaunchedAsLoginItem(arguments: ["AetherMail"]))
    }

    @MainActor
    func testScheduledSyncPeriodicTicksPauseResumeAndOfflineSkip() async throws {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let scheduler = BackgroundSyncScheduler(userDefaults: defaults)
        defer { scheduler.stop() }

        var tickCount = 0
        scheduler.start(customTickIntervalForTesting: 0.08) {
            tickCount += 1
        }

        try await Task.sleep(nanoseconds: 550_000_000)
        XCTAssertGreaterThanOrEqual(tickCount, 2, "DispatchSourceTimer must drive periodic background sync ticks")
        XCTAssertNotNil(scheduler.nextSyncAt)

        scheduler.pause()
        XCTAssertNil(scheduler.nextSyncAt)
        let pausedBaseline = tickCount
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(tickCount, pausedBaseline, "Paused scheduler must not fire ticks")

        scheduler.resume()
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertGreaterThan(tickCount, pausedBaseline, "Resumed scheduler must fire again")

        scheduler.setNetworkAvailable(false)
        XCTAssertNil(scheduler.nextSyncAt)
        let offlineBaseline = tickCount
        try await Task.sleep(nanoseconds: 220_000_000)
        XCTAssertEqual(tickCount, offlineBaseline, "Offline scheduler must skip polling ticks cleanly")

        scheduler.setNetworkAvailable(true)
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertGreaterThan(tickCount, offlineBaseline, "Reconnected scheduler must resume ticks")
    }

    @MainActor
    func testLowPowerModeAdaptiveIntervalScaling() {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let scheduler = BackgroundSyncScheduler(userDefaults: defaults)
        XCTAssertEqual(scheduler.intervalSeconds, 180)
        XCTAssertEqual(scheduler.effectiveIntervalSeconds, 180)

        scheduler.updateLowPowerModeForTesting(true)
        XCTAssertEqual(scheduler.effectiveIntervalSeconds, 360)

        scheduler.intervalSeconds = 60
        XCTAssertEqual(scheduler.effectiveIntervalSeconds, 300)

        scheduler.lowPowerAdaptiveEnabled = false
        XCTAssertEqual(scheduler.effectiveIntervalSeconds, 60)

        scheduler.intervalSeconds = 0
        XCTAssertEqual(scheduler.effectiveIntervalSeconds, 0)
    }

    @MainActor
    func testParallelSyncAndPerAccountTimeoutPreventsSingleServerHang() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let scheduler = BackgroundSyncScheduler(userDefaults: defaults)
        let accounts = [
            AccountConfig(id: "acc-hang", email: "hang@example.com", provider: .customImap, authKind: .appPassword),
            AccountConfig(id: "acc-fast-1", email: "fast1@gmail.com", provider: .gmail, authKind: .oauth2Pkce),
            AccountConfig(id: "acc-fast-2", email: "fast2@qq.com", provider: .qq, authKind: .appPassword)
        ]

        final class SyncedOrderBox: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ id: String) {
                lock.lock()
                items.append(id)
                lock.unlock()
            }
            func snapshot() -> [String] {
                lock.lock()
                defer { lock.unlock() }
                return items
            }
        }
        let syncedOrder = SyncedOrderBox()
        let startedAt = Date()

        let report = await scheduler.runSyncCycle(
            accounts: accounts,
            credentialsProvider: { _ in .password(username: "u", secret: "p") },
            syncAction: { acc, _ in
                if acc.id == "acc-hang" {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    return
                }
                try? await Task.sleep(nanoseconds: 100_000_000)
                syncedOrder.append(acc.id)
            },
            manual: false,
            perAccountTimeoutSeconds: 0.25,
            maxConcurrent: 3
        )

        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertLessThan(elapsed, 0.90, "Hung account must soft-timeout without stalling fast accounts")
        XCTAssertFalse(scheduler.isSyncing)
        XCTAssertEqual(report.syncedCount, 2)
        XCTAssertEqual(Set(syncedOrder.snapshot()), Set(["acc-fast-1", "acc-fast-2"]))
        XCTAssertEqual(report.failedAccounts, ["acc-hang"])
        XCTAssertEqual(scheduler.consecutiveFailuresByAccount["acc-hang"], 1)
        XCTAssertNotNil(scheduler.backoffUntilByAccount["acc-hang"])

        // Automatic follow-up tick respects exponential backoff on acc-hang
        let secondAutoReport = await scheduler.runSyncCycle(
            accounts: accounts,
            credentialsProvider: { _ in .password(username: "u", secret: "p") },
            syncAction: { _, _ in },
            manual: false,
            perAccountTimeoutSeconds: 0.25,
            maxConcurrent: 3
        )
        XCTAssertEqual(secondAutoReport.syncedCount, 2)
        XCTAssertEqual(secondAutoReport.skippedCount, 1)

        // Allow cancelled hung task defer to release in-flight slot cleanly
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Manual retry overrides backoff
        let manualReport = await scheduler.runSyncCycle(
            accounts: accounts,
            credentialsProvider: { _ in .password(username: "u", secret: "p") },
            syncAction: { _, _ in },
            manual: true,
            perAccountTimeoutSeconds: 0.5,
            maxConcurrent: 3
        )
        XCTAssertEqual(manualReport.syncedCount, 3)
        XCTAssertNil(scheduler.backoffUntilByAccount["acc-hang"])
    }

    @MainActor
    func testQuietBackgroundSyncAvoidsToastSpamAndRedundantReloads() async {
        let (defaults, suite) = makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let proxy = CountingCoreClientProxy(inner: MockCoreClient())
        let vm = InboxViewModel(coreClient: proxy)
        let scheduler = BackgroundSyncScheduler(userDefaults: defaults)
        await vm.loadInitial()

        proxy.resetCounts()
        vm.toastMessage = nil
        vm.errorMessage = nil

        await vm.syncAllAccounts(
            keychainStore: DummyKeychainStore(),
            fullSync: false,
            manual: false,
            scheduler: scheduler
        )
        XCTAssertGreaterThan(proxy.syncAccountCalls, 0)
        XCTAssertNil(vm.toastMessage, "Quiet background sync must not spam toast banners")
        XCTAssertEqual(proxy.listMessagesCalls, 0, "Quiet background sync with no change events must not force full UI reload")

        // Burst of 5 messagesChanged events + 1 syncCompleted coalesces to a single listMessages refresh
        proxy.resetCounts()
        let burst: [CoreEvent] = [
            .messagesChanged(accountId: "acc-gmail", folderId: "INBOX", messageIds: ["m1"]),
            .messagesChanged(accountId: "acc-gmail", folderId: "INBOX", messageIds: ["m1"]),
            .messagesChanged(accountId: "acc-qq", folderId: "INBOX", messageIds: ["m2"]),
            .messagesChanged(accountId: "acc-qq", folderId: "INBOX", messageIds: ["m2"]),
            .messagesChanged(accountId: "acc-outlook", folderId: "INBOX", messageIds: ["m3"]),
            .syncCompleted(accountId: "acc-gmail", newMessages: 1, updatedMessages: 0, phase: .headersFast)
        ]
        await vm.handleCoreEventBatch(burst)
        XCTAssertEqual(proxy.listMessagesCalls, 1, "Event batch must coalesce burst messagesChanged/syncCompleted into a single refresh")
    }

    @MainActor
    func testAntiFreezeInteractiveQueueNeverBlockedByHungBackgroundSync() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-antifreeze-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coreClient = try AetherCoreClient(
            config: CoreConfig(dataDir: tempDir.path, logLevel: "info", enableSearch: true)
        )
        let stallServer = try await SlowStallingLoopbackServer()
        defer { stallServer.stop() }

        let account = AccountConfig(
            id: "acc-stalled",
            email: "stalled@gmail.com",
            displayName: "Stalled Test Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce,
            apiBaseUrl: "http://127.0.0.1:\(stallServer.port)"
        )
        _ = try await coreClient.upsertAccount(account)

        let creds = CredentialPayload.oauth2(
            accessToken: "mock-access",
            refreshToken: "mock-refresh",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "https://mail.google.com/"
        )

        let bgTask = Task.detached(priority: .utility) {
            try? await coreClient.syncAccount(accountId: account.id, credentials: creds, fullSync: false)
        }
        defer { bgTask.cancel() }

        await stallServer.waitForFirstAcceptedRequest()

        // While backgroundSyncQueue is actively stuck on the stalled loopback HTTP socket,
        // verify interactiveQueue RPCs and the main thread remain responsive (< 250ms each).
        var maxLatency: TimeInterval = 0
        for i in 0..<20 {
            let start = Date()
            switch i % 4 {
            case 0:
                _ = try await coreClient.listAccounts()
            case 1:
                _ = try await coreClient.listMessages(ListMessagesQuery(limit: 50))
            case 2:
                _ = try await coreClient.searchMessages(SearchRequest(query: "test", limit: 20))
            default:
                _ = try await coreClient.getStorageStats()
            }
            let elapsed = Date().timeIntervalSince(start)
            maxLatency = max(maxLatency, elapsed)
            await Task.yield()
        }

        XCTAssertLessThan(
            maxLatency,
            0.35,
            "Interactive UI RPC latency (\(maxLatency)s) spiked while backgroundSyncQueue was stalled!"
        )
    }
}
