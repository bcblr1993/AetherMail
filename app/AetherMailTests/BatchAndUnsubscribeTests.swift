import XCTest
@testable import AetherMail

@MainActor
final class BatchAndUnsubscribeTests: XCTestCase {
    func testUnsubscribeParserHandlesRFC2369AndRFC8058AndBlocksUnsafeSchemes() {
        let headers = [
            HeaderPair(name: "List-Unsubscribe", value: "<mailto:unsub@news.example?subject=unsubscribe>, <https://news.example/unsub?id=42>"),
            HeaderPair(name: "List-Unsubscribe-Post", value: "List-Unsubscribe=One-Click")
        ]
        let parsed = UnsubscribeParser.parse(headers: headers)
        XCTAssertEqual(parsed?.httpsURL?.absoluteString, "https://news.example/unsub?id=42")
        XCTAssertEqual(parsed?.mailtoURL?.absoluteString, "mailto:unsub@news.example?subject=unsubscribe")
        XCTAssertEqual(parsed?.supportsOneClickPost, true)
        XCTAssertEqual(parsed?.primaryURL?.scheme, "https")

        let unsafeHeaders = [
            HeaderPair(name: "List-Unsubscribe", value: "<javascript:alert(1)>, <file:///etc/passwd>")
        ]
        XCTAssertNil(UnsubscribeParser.parse(headers: unsafeHeaders))
    }

    func testMultiSelectBatchActionsAndUndoArchive() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()
        XCTAssertEqual(vm.filteredMessages.count, 4)

        // Select range m1..m2 and batch mark read
        await vm.selectMessage(id: "m1")
        vm.selectRange(to: "m2")
        XCTAssertEqual(vm.selectedMessageIds, Set(["m1", "m2"]))

        await vm.batchSetRead(true)
        XCTAssertTrue(vm.messages.first(where: { $0.id == "m1" })?.isRead == true)
        XCTAssertTrue(vm.messages.first(where: { $0.id == "m2" })?.isRead == true)

        // Select m2 + m3 via toggleSelection and batch archive, then undo
        vm.toggleSelection(id: "m3")
        XCTAssertEqual(vm.selectedMessageIds, Set(["m2", "m3"]))
        await vm.batchArchiveSelected()
        XCTAssertEqual(vm.filteredMessages.count, 2)
        XCTAssertNotNil(vm.pendingUndoAction)
        XCTAssertEqual(vm.pendingUndoAction?.entries.count, 2)

        await vm.undoLastAction()
        XCTAssertNil(vm.pendingUndoAction)
        XCTAssertEqual(vm.filteredMessages.count, 4)
        XCTAssertEqual(vm.toastMessage, "已撤销操作")
    }

    func testMarkAllUnreadAsReadInCurrentView() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        XCTAssertGreaterThan(vm.filteredMessages.filter { !$0.isRead }.count, 0)
        await vm.markAllUnreadAsReadInCurrentView()
        XCTAssertEqual(vm.filteredMessages.filter { !$0.isRead }.count, 0)
    }
}
