import XCTest
@testable import AetherMail

@MainActor
final class SearchViewModelTests: XCTestCase {
    func testQueryDebouncingCoalescesRapidTyping() async throws {
        let mock = MockCoreClient()
        let vm = SearchViewModel(coreClient: mock, debounceNanoseconds: 60_000_000)
        vm.open()

        vm.updateQuery("验")
        vm.updateQuery("验证")
        vm.updateQuery("验证码")

        // Wait slightly longer than debounce window
        try await Task.sleep(nanoseconds: 140_000_000)

        let calls = await mock.searchCalls
        XCTAssertEqual(calls.count, 1, "Rapid query updates should debounce to a single RPC")
        XCTAssertEqual(calls.first?.query, "验证码")
        XCTAssertEqual(vm.results.map(\.message.id), ["m1"])
    }

    func testSyntaxChipInsertionAndLatencyReadout() async {
        let mock = MockCoreClient()
        let vm = SearchViewModel(coreClient: mock, debounceNanoseconds: 10_000_000)
        vm.open()

        vm.insertSyntaxChip("has:attachment")
        XCTAssertEqual(vm.query, "has:attachment")

        await vm.executeSearchNow()

        XCTAssertEqual(vm.tookMs, 4)
        XCTAssertEqual(vm.totalHits, 2)
        XCTAssertEqual(vm.results.map(\.message.id), ["m2", "m4"])

        // Appending a second chip separates with single space and avoids duplicate
        vm.updateQuery("账单")
        vm.insertSyntaxChip("has:attachment")
        XCTAssertEqual(vm.query, "账单 has:attachment")
        vm.insertSyntaxChip("has:attachment")
        XCTAssertEqual(vm.query, "账单 has:attachment")
    }

    func testJumpToMailSelectionClosesModalAndNotifies() async {
        let mock = MockCoreClient()
        let vm = SearchViewModel(coreClient: mock)
        vm.open()
        vm.query = "顺丰"
        await vm.executeSearchNow()

        let hit = try? XCTUnwrap(vm.results.first)
        XCTAssertNotNil(hit)

        var jumpedId: String?
        if let hit {
            await vm.selectResult(hit) { id in
                jumpedId = id
            }
        }

        XCTAssertFalse(vm.isPresented)
        XCTAssertEqual(vm.selectedHitMessageId, "m3")
        XCTAssertEqual(jumpedId, "m3")
    }
}
