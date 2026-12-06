import Foundation
import Observation

@MainActor
@Observable
public final class RulesViewModel {
    public var rules: [RuleDefinition] = []
    public var isLoading: Bool = false
    public var isBackfilling: Bool = false
    public var backfillScannedCount: UInt64 = 0
    public var backfillMatchedCount: UInt64 = 0
    public var lastBackfillResult: BackfillResult?
    public var errorMessage: String?
    public var toastMessage: String?

    private let coreClient: any CoreClientProtocol

    public init(coreClient: any CoreClientProtocol) {
        self.coreClient = coreClient
    }

    public var enabledRulesCount: Int {
        rules.filter(\.enabled).count
    }

    public func loadRules() async {
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil
        do {
            rules = try await coreClient.listRules()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func toggleRule(id: String) async {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        var updated = rules[idx]
        updated.enabled.toggle()
        updated.updatedAt = Date()

        do {
            let saved = try await coreClient.saveRule(updated)
            rules[idx] = saved
            toastMessage = "\(saved.name) 已\(saved.enabled ? "启用" : "暂停")"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func createRule(
        name: String,
        condition: RuleConditionGroup,
        actions: [RuleAction],
        accountId: String? = nil,
        stopProcessing: Bool = false
    ) async {
        let now = Date()
        let nextPriority = (rules.map(\.priority).max() ?? 0) + 1
        let rule = RuleDefinition(
            id: "rule-\(UUID().uuidString)",
            name: name,
            enabled: true,
            priority: nextPriority,
            accountId: accountId,
            stopProcessing: stopProcessing,
            condition: condition,
            actions: actions,
            createdAt: now,
            updatedAt: now
        )
        do {
            let saved = try await coreClient.saveRule(rule)
            rules.append(saved)
            toastMessage = "已创建规则「\(saved.name)」"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func updateRule(_ rule: RuleDefinition) async {
        var updated = rule
        updated.updatedAt = Date()
        do {
            let saved = try await coreClient.saveRule(updated)
            if let idx = rules.firstIndex(where: { $0.id == saved.id }) {
                rules[idx] = saved
            } else {
                rules.append(saved)
            }
            toastMessage = "已更新规则「\(saved.name)」"
        } catch {
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func deleteRule(id: String) async {
        do {
            try await coreClient.deleteRule(ruleId: id)
            rules.removeAll { $0.id == id }
            toastMessage = "规则已删除"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func runAllEnabledBackfill() async {
        let enabled = rules.filter(\.enabled)
        guard !enabled.isEmpty else { return }
        isBackfilling = true
        backfillScannedCount = 0
        backfillMatchedCount = 0
        errorMessage = nil
        defer { isBackfilling = false }

        var totalModified: UInt64 = 0
        for rule in enabled {
            do {
                let res = try await coreClient.runRuleBackfill(
                    BackfillRequest(ruleId: rule.id, accountId: rule.accountId, batchSize: 500, dryRun: false)
                )
                lastBackfillResult = res
                totalModified += res.modifiedCount
            } catch {
                errorMessage = FriendlyErrorTranslator.translate(error).summary
                return
            }
        }
        toastMessage = "补跑完成：共处理 \(totalModified) 封邮件"
    }

    public func triggerBackfill(ruleId: String, accountId: String? = nil, dryRun: Bool = false) async {
        isBackfilling = true
        errorMessage = nil
        defer { isBackfilling = false }

        do {
            let result = try await coreClient.runRuleBackfill(
                BackfillRequest(ruleId: ruleId, accountId: accountId, batchSize: 500, dryRun: dryRun)
            )
            lastBackfillResult = result
            toastMessage = dryRun
                ? "预演命中 \(result.matchedCount) 封（共扫描 \(result.scannedCount) 封）"
                : "补跑完成：已处理 \(result.modifiedCount) 封邮件"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func handleCoreEvent(_ event: CoreEvent) {
        if case let .ruleBackfillProgress(_, scanned, matched, done) = event {
            backfillScannedCount = scanned
            backfillMatchedCount = matched
            isBackfilling = !done
        }
    }
}
