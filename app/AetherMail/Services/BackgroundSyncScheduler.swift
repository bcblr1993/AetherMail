import Foundation
import Observation

public struct SyncCycleReport: Sendable, Equatable {
    public let syncedCount: Int
    public let skippedCount: Int
    public let failedAccounts: [String]
    public let lastErrorMessage: String?
    public let hadNewActivity: Bool

    public init(
        syncedCount: Int = 0,
        skippedCount: Int = 0,
        failedAccounts: [String] = [],
        lastErrorMessage: String? = nil,
        hadNewActivity: Bool = false
    ) {
        self.syncedCount = syncedCount
        self.skippedCount = skippedCount
        self.failedAccounts = failedAccounts
        self.lastErrorMessage = lastErrorMessage
        self.hadNewActivity = hadNewActivity
    }
}

private enum RawAccountSyncOutcome: Sendable {
    case succeeded
    case timedOut
    case errored(any Error)
}

private enum AccountSyncOutcome: Sendable {
    case succeeded
    case skippedBusy
    case timedOut(String)
    case authFailed(String)
    case failed(String)
}

@MainActor
@Observable
public final class BackgroundSyncScheduler {
    public static let syncIntervalKey = "AetherMail.SyncIntervalSeconds"
    public static let lowPowerAdaptiveKey = "AetherMail.LowPowerAdaptiveSync"

    public var intervalSeconds: Int {
        didSet {
            userDefaults.set(intervalSeconds, forKey: Self.syncIntervalKey)
            rescheduleTimer()
        }
    }

    public var lowPowerAdaptiveEnabled: Bool {
        didSet {
            userDefaults.set(lowPowerAdaptiveEnabled, forKey: Self.lowPowerAdaptiveKey)
            rescheduleTimer()
        }
    }

    public var isSyncing: Bool = false
    public var isPaused: Bool = false {
        didSet { rescheduleTimer() }
    }
    public var isNetworkAvailable: Bool = true {
        didSet { rescheduleTimer() }
    }
    public private(set) var isLowPowerMode: Bool = false
    public var lastSyncAt: Date?
    public var nextSyncAt: Date?
    public var lastSyncSummary: String?
    public var activeSyncCount: Int = 0
    public var consecutiveFailuresByAccount: [String: Int] = [:]
    public var backoffUntilByAccount: [String: Date] = [:]
    public var authPausedAccounts: Set<String> = []

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored nonisolated(unsafe) private var timer: DispatchSourceTimer?
    @ObservationIgnored nonisolated(unsafe) private var powerObserver: NSObjectProtocol?
    @ObservationIgnored private var onTick: (@MainActor () async -> Void)?
    @ObservationIgnored private var customTickIntervalForTesting: TimeInterval?
    @ObservationIgnored private var inFlightAccountIds: Set<String> = []

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults

        let savedInterval = userDefaults.object(forKey: Self.syncIntervalKey) as? Int
        self.intervalSeconds = savedInterval ?? 180

        if userDefaults.object(forKey: Self.lowPowerAdaptiveKey) != nil {
            self.lowPowerAdaptiveEnabled = userDefaults.bool(forKey: Self.lowPowerAdaptiveKey)
        } else {
            self.lowPowerAdaptiveEnabled = true
        }

        self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        installPowerObserver()
    }

    deinit {
        timer?.cancel()
        timer = nil
        if let powerObserver {
            NotificationCenter.default.removeObserver(powerObserver)
        }
    }

    public var effectiveIntervalSeconds: Int {
        guard intervalSeconds > 0 else { return 0 }
        if lowPowerAdaptiveEnabled && isLowPowerMode {
            return max(intervalSeconds * 2, 300)
        }
        return intervalSeconds
    }

    public func updateLowPowerModeForTesting(_ enabled: Bool) {
        isLowPowerMode = enabled
        rescheduleTimer()
    }

    public func setNetworkAvailable(_ available: Bool) {
        if isNetworkAvailable != available {
            isNetworkAvailable = available
        }
    }

    public func pause() {
        isPaused = true
    }

    public func resume() {
        isPaused = false
    }

    public func start(
        customTickIntervalForTesting: TimeInterval? = nil,
        onTick: @escaping @MainActor () async -> Void
    ) {
        self.onTick = onTick
        self.customTickIntervalForTesting = customTickIntervalForTesting
        rescheduleTimer()
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        nextSyncAt = nil
        onTick = nil
        customTickIntervalForTesting = nil
    }

    public func restart() {
        rescheduleTimer()
    }

    public func rescheduleTimer() {
        timer?.cancel()
        timer = nil

        guard onTick != nil else {
            nextSyncAt = nil
            return
        }

        let effective = effectiveIntervalSeconds
        guard !isPaused, isNetworkAvailable, effective > 0 else {
            nextSyncAt = nil
            return
        }

        let intervalSec: TimeInterval = customTickIntervalForTesting ?? TimeInterval(effective)
        guard intervalSec > 0 else {
            nextSyncAt = nil
            return
        }

        nextSyncAt = Date().addingTimeInterval(intervalSec)

        let intervalMs = max(20, Int((intervalSec * 1000.0).rounded()))
        let leewayMs = customTickIntervalForTesting != nil
            ? 10
            : max(2000, (effective / 10) * 1000)

        timer = Self.createBackgroundTimer(
            intervalMs: intervalMs,
            leewayMs: leewayMs,
            target: self,
            intervalSec: intervalSec
        )
    }

    nonisolated private static func createBackgroundTimer(
        intervalMs: Int,
        leewayMs: Int,
        target: BackgroundSyncScheduler,
        intervalSec: TimeInterval
    ) -> DispatchSourceTimer {
        let queue = DispatchQueue(label: "com.aethermail.scheduler.timer", qos: .utility)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now() + .milliseconds(intervalMs),
            repeating: .milliseconds(intervalMs),
            leeway: .milliseconds(leewayMs)
        )
        source.setEventHandler { [weak target] in
            Task { @MainActor [weak target] in
                await target?.handleTimerFired(intervalSec: intervalSec)
            }
        }
        source.resume()
        return source
    }

    private func handleTimerFired(intervalSec: TimeInterval) async {
        guard let onTick, !isPaused, isNetworkAvailable, effectiveIntervalSeconds > 0 else {
            nextSyncAt = nil
            return
        }
        nextSyncAt = Date().addingTimeInterval(intervalSec)
        guard !isSyncing else { return }
        await onTick()
    }

    private func installPowerObserver() {
        powerObserver = NotificationCenter.default.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
                self.rescheduleTimer()
            }
        }
    }

    public func runSyncCycle(
        accounts: [AccountConfig],
        credentialsProvider: @MainActor (AccountConfig) -> CredentialPayload?,
        syncAction: @escaping @Sendable (AccountConfig, CredentialPayload) async throws -> Void,
        manual: Bool,
        perAccountTimeoutSeconds: TimeInterval = 45.0,
        maxConcurrent: Int = 3
    ) async -> SyncCycleReport {
        if isSyncing {
            return SyncCycleReport(skippedCount: accounts.filter(\.syncEnabled).count)
        }
        if !manual && (isPaused || !isNetworkAvailable) {
            return SyncCycleReport(skippedCount: accounts.filter(\.syncEnabled).count)
        }

        let now = Date()
        if manual {
            backoffUntilByAccount.removeAll()
            authPausedAccounts.removeAll()
        }

        var eligible: [(AccountConfig, CredentialPayload)] = []
        var skippedCount = 0
        var lastError: String?

        for acc in accounts where acc.syncEnabled {
            if !manual {
                if authPausedAccounts.contains(acc.id) {
                    skippedCount += 1
                    continue
                }
                if let backoffUntil = backoffUntilByAccount[acc.id], backoffUntil > now {
                    skippedCount += 1
                    continue
                }
            }
            if inFlightAccountIds.contains(acc.id) {
                skippedCount += 1
                continue
            }
            guard let creds = credentialsProvider(acc) else {
                skippedCount += 1
                if manual {
                    lastError = "账号 \(acc.email) 缺少钥匙串凭据，请重新接入"
                }
                continue
            }
            eligible.append((acc, creds))
        }

        guard !eligible.isEmpty else {
            lastSyncSummary = lastError ?? (skippedCount > 0 ? "部分账号等待重试或离线跳过" : "无启用同步的账号")
            return SyncCycleReport(
                syncedCount: 0,
                skippedCount: skippedCount,
                failedAccounts: [],
                lastErrorMessage: lastError,
                hadNewActivity: false
            )
        }

        isSyncing = true
        defer {
            isSyncing = false
            activeSyncCount = 0
        }

        let batchLimit = max(1, maxConcurrent)
        var syncedCount = 0
        var failedAccounts: [String] = []

        var index = 0
        while index < eligible.count {
            let end = min(index + batchLimit, eligible.count)
            let batch = Array(eligible[index..<end])
            index = end

            for (acc, _) in batch {
                inFlightAccountIds.insert(acc.id)
            }
            activeSyncCount = batch.count

            let rawResults: [(AccountConfig, RawAccountSyncOutcome)] = await withTaskGroup(
                of: (AccountConfig, RawAccountSyncOutcome).self
            ) { group in
                for (acc, creds) in batch {
                    let timeoutNs = UInt64(max(0.05, perAccountTimeoutSeconds) * 1_000_000_000)
                    group.addTask(priority: .utility) {
                        let outcome = await Self.executeWithSoftTimeout(timeoutNanoseconds: timeoutNs) {
                            try await syncAction(acc, creds)
                        } onUnderlyingComplete: { [weak self] in
                            Task { @MainActor [weak self] in
                                self?.inFlightAccountIds.remove(acc.id)
                            }
                        }
                        return (acc, outcome)
                    }
                }
                var collected: [(AccountConfig, RawAccountSyncOutcome)] = []
                for await pair in group {
                    collected.append(pair)
                }
                return collected
            }

            let batchResults: [(AccountConfig, AccountSyncOutcome)] = rawResults.map { acc, raw in
                switch raw {
                case .succeeded:
                    return (acc, .succeeded)
                case .timedOut:
                    return (acc, .timedOut("服务器响应超时，已跳过以保持界面流畅"))
                case let .errored(err):
                    return (acc, Self.classifyError(err))
                }
            }

            for (acc, outcome) in batchResults {
                switch outcome {
                case .succeeded:
                    inFlightAccountIds.remove(acc.id)
                    syncedCount += 1
                    consecutiveFailuresByAccount[acc.id] = 0
                    backoffUntilByAccount.removeValue(forKey: acc.id)
                    authPausedAccounts.remove(acc.id)
                case .skippedBusy:
                    skippedCount += 1
                case let .authFailed(msg):
                    inFlightAccountIds.remove(acc.id)
                    failedAccounts.append(acc.id)
                    authPausedAccounts.insert(acc.id)
                    consecutiveFailuresByAccount[acc.id, default: 0] += 1
                    lastError = "\(acc.email) 授权失效：\(msg)"
                case let .timedOut(msg):
                    failedAccounts.append(acc.id)
                    applyBackoff(for: acc.id)
                    lastError = "\(acc.email) 同步超时：\(msg)"
                case let .failed(msg):
                    inFlightAccountIds.remove(acc.id)
                    failedAccounts.append(acc.id)
                    applyBackoff(for: acc.id)
                    lastError = "\(acc.email) 同步失败：\(msg)"
                }
            }
        }

        lastSyncAt = Date()
        if effectiveIntervalSeconds > 0 && !isPaused && isNetworkAvailable {
            let nextSec = customTickIntervalForTesting ?? TimeInterval(effectiveIntervalSeconds)
            nextSyncAt = Date().addingTimeInterval(nextSec)
        }

        if failedAccounts.isEmpty {
            lastSyncSummary = "已同步 \(syncedCount) 个邮箱"
            AppLogger.sync.info("Sync cycle completed: synced=\(syncedCount, privacy: .public) skipped=\(skippedCount, privacy: .public) manual=\(manual, privacy: .public)")
        } else {
            lastSyncSummary = lastError ?? "\(failedAccounts.count) 个邮箱同步受限"
            AppLogger.sync.warning("Sync cycle partial/failed: synced=\(syncedCount, privacy: .public) failed=\(failedAccounts.count, privacy: .public) skipped=\(skippedCount, privacy: .public) manual=\(manual, privacy: .public)")
        }

        return SyncCycleReport(
            syncedCount: syncedCount,
            skippedCount: skippedCount,
            failedAccounts: failedAccounts,
            lastErrorMessage: lastError,
            hadNewActivity: syncedCount > 0
        )
    }

    private func applyBackoff(for accountId: String) {
        let failures = (consecutiveFailuresByAccount[accountId] ?? 0) + 1
        consecutiveFailuresByAccount[accountId] = failures
        let base = max(60, effectiveIntervalSeconds)
        let exponent = min(failures - 1, 5)
        let delay = min(Double(base) * pow(2.0, Double(exponent)), 1800.0)
        backoffUntilByAccount[accountId] = Date().addingTimeInterval(delay)
    }

    nonisolated private static func executeWithSoftTimeout(
        timeoutNanoseconds: UInt64,
        operation: @escaping @Sendable () async throws -> Void,
        onUnderlyingComplete: @escaping @Sendable () -> Void
    ) async -> RawAccountSyncOutcome {
        final class ResumeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var resumed = false
            func tryResume() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if resumed { return false }
                resumed = true
                return true
            }
        }

        let gate = ResumeGate()
        return await withCheckedContinuation { continuation in
            let opTask = Task.detached(priority: .utility) {
                defer { onUnderlyingComplete() }
                do {
                    try await operation()
                    if gate.tryResume() {
                        continuation.resume(returning: .succeeded)
                    }
                } catch {
                    if gate.tryResume() {
                        continuation.resume(returning: .errored(error))
                    }
                }
            }

            Task.detached(priority: .utility) {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                if gate.tryResume() {
                    opTask.cancel()
                    continuation.resume(returning: .timedOut)
                }
            }
        }
    }

    private static func classifyError(_ error: Error) -> AccountSyncOutcome {
        if let coreErr = error as? CoreClientError,
           case let .rpcError(rpc) = coreErr,
           rpc.code == .authError {
            return .authFailed(FriendlyErrorTranslator.translate(error).summary)
        }
        let lower = error.localizedDescription.lowercased()
        if lower.contains("401") || lower.contains("unauthorized") || lower.contains("authentication") || lower.contains("授权") {
            return .authFailed(FriendlyErrorTranslator.translate(error).summary)
        }
        return .failed(FriendlyErrorTranslator.translate(error).summary)
    }
}
