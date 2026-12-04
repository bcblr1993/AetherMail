import XCTest
@testable import AetherMail

@MainActor
final class RulesViewModelTests: XCTestCase {
    func testLoadAndToggleRuleEnableDisable() async {
        let mock = MockCoreClient()
        let vm = RulesViewModel(coreClient: mock)

        await vm.loadRules()
        XCTAssertEqual(vm.rules.count, 2)
        XCTAssertEqual(vm.enabledRulesCount, 1)

        // Toggle rule r1 from true -> false
        await vm.toggleRule(id: "r1")
        XCTAssertEqual(vm.rules.first(where: { $0.id == "r1" })?.enabled, false)
        XCTAssertEqual(vm.enabledRulesCount, 0)

        let saved = await mock.savedRules
        XCTAssertEqual(saved.last?.id, "r1")
        XCTAssertEqual(saved.last?.enabled, false)
    }

    func testCreateAndDeleteRule() async {
        let mock = MockCoreClient()
        let vm = RulesViewModel(coreClient: mock)
        await vm.loadRules()

        let condition = RuleConditionGroup(
            op: .and,
            predicates: [RulePredicate(field: .fromDomain, operatorKind: .equals, value: "sf-express.com")]
        )
        await vm.createRule(
            name: "顺丰通知自动星标",
            condition: condition,
            actions: [.star, .addLabel(label: "物流")],
            accountId: "acc-qq",
            stopProcessing: true
        )

        XCTAssertEqual(vm.rules.count, 3)
        let created = vm.rules.last
        XCTAssertEqual(created?.name, "顺丰通知自动星标")
        XCTAssertEqual(created?.stopProcessing, true)
        XCTAssertEqual(created?.accountId, "acc-qq")

        if let createdId = created?.id {
            await vm.deleteRule(id: createdId)
            XCTAssertEqual(vm.rules.count, 2)
            let deletedIds = await mock.deletedRuleIds
            XCTAssertEqual(deletedIds, [createdId])
        } else {
            XCTFail("Expected created rule to have an id")
        }
    }

    func testHistoricalBackfillTriggerAndProgressEvents() async {
        let mock = MockCoreClient()
        let vm = RulesViewModel(coreClient: mock)
        await vm.loadRules()

        await vm.triggerBackfill(ruleId: "r1", accountId: nil, dryRun: true)
        XCTAssertEqual(vm.lastBackfillResult?.dryRun, true)
        XCTAssertEqual(vm.lastBackfillResult?.matchedCount, 42)
        XCTAssertEqual(vm.lastBackfillResult?.modifiedCount, 0)

        vm.handleCoreEvent(.ruleBackfillProgress(ruleId: "r1", scanned: 250, matched: 20, done: false))
        XCTAssertTrue(vm.isBackfilling)
        XCTAssertEqual(vm.backfillScannedCount, 250)
        XCTAssertEqual(vm.backfillMatchedCount, 20)

        vm.handleCoreEvent(.ruleBackfillProgress(ruleId: "r1", scanned: 500, matched: 42, done: true))
        XCTAssertFalse(vm.isBackfilling)
        XCTAssertEqual(vm.backfillScannedCount, 500)
        XCTAssertEqual(vm.backfillMatchedCount, 42)
    }

    func testNestedAndOrConditionBuilder() async {
        let mock = MockCoreClient()
        let vm = RulesViewModel(coreClient: mock)
        await vm.loadRules()

        let nestedOrGroup = RuleConditionGroup(
            op: .or,
            predicates: [
                RulePredicate(field: .subject, operatorKind: .contains, value: "账单"),
                RulePredicate(field: .hasAttachment, operatorKind: .isTrue, value: "true")
            ]
        )
        let rootAndGroup = RuleConditionGroup(
            op: .and,
            predicates: [
                RulePredicate(field: .fromDomain, operatorKind: .equals, value: "cmbchina.com")
            ],
            groups: [nestedOrGroup]
        )

        await vm.createRule(
            name: "招行账单嵌套规则",
            condition: rootAndGroup,
            actions: [.addLabel(label: "账单"), .star],
            accountId: "acc-qq",
            stopProcessing: false
        )

        let created = vm.rules.last
        XCTAssertEqual(created?.condition.op, .and)
        XCTAssertEqual(created?.condition.predicates.count, 1)
        XCTAssertEqual(created?.condition.groups.count, 1)
        XCTAssertEqual(created?.condition.groups.first?.op, .or)
        XCTAssertEqual(created?.condition.groups.first?.predicates.count, 2)
    }
}
