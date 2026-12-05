import XCTest
@testable import AetherMail

@MainActor
final class InboxViewModelTests: XCTestCase {
    func testInitialLoadAndCounts() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)

        await vm.loadInitial()

        XCTAssertNil(vm.errorMessage)
        XCTAssertEqual(vm.accounts.count, 3)
        XCTAssertEqual(vm.unifiedCount, 4)
        XCTAssertEqual(vm.starredCount, 2)
        XCTAssertEqual(vm.otpCount, 1)
        XCTAssertEqual(vm.inTransitLogisticsCount, 1)
        XCTAssertEqual(vm.filteredMessages.count, 4)
    }

    func testSmartViewsAndPerAccountFiltering() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        await vm.selectView(.starred)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m2", "m4"])

        await vm.selectView(.otp)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m1"])

        await vm.selectView(.bill)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m2"])

        await vm.selectView(.logistics)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m3"])

        await vm.selectView(.account("acc-qq"))
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m2", "m3"])

        await vm.selectView(.account("acc-gmail"))
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m1"])

        await vm.selectView(.account("acc-outlook"))
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m4"])
    }

    func testQuickFilterChips() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        vm.setQuickFilter(.unread)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m1", "m2"])

        vm.setQuickFilter(.extracted)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m1", "m2", "m3"])

        vm.setQuickFilter(.attachment)
        XCTAssertEqual(vm.filteredMessages.map(\.id), ["m2", "m4"])

        vm.setQuickFilter(.all)
        XCTAssertEqual(vm.filteredMessages.count, 4)
    }

    func testJKKeyboardSelectionAndEArchiveAndStar() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        await vm.selectMessage(id: "m1")
        XCTAssertEqual(vm.selectedMessageId, "m1")

        // J moves down
        vm.moveSelectionNext()
        XCTAssertEqual(vm.selectedMessageId, "m2")

        // K moves back up
        vm.moveSelectionPrevious()
        XCTAssertEqual(vm.selectedMessageId, "m1")

        // K at top stays at first item
        vm.moveSelectionPrevious()
        XCTAssertEqual(vm.selectedMessageId, "m1")

        // Toggle star
        await vm.toggleStarSelected()
        XCTAssertTrue(vm.messages.first(where: { $0.id == "m1" })?.isStarred == true)

        // E archives current selected message
        await vm.archiveSelected()
        XCTAssertFalse(vm.messages.contains(where: { $0.id == "m1" }))
        let archivedCalls = await mock.archivedMessageIds
        XCTAssertEqual(archivedCalls, [["m1"]])
    }

    func testRealtimeIncomingMailEventHandling() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        let incoming = MessageSummary(
            id: "m-live-otp",
            accountId: "acc-qq",
            folderId: "inbox-qq",
            subject: "【腾讯云】敏感操作验证码：772819",
            from: EmailAddress(name: "腾讯云安全中心", address: "security@cloud.tencent.com"),
            snippet: "验证码 772819，5 分钟内有效",
            receivedAt: SampleFixtures.now.addingTimeInterval(60),
            isRead: false,
            isStarred: false,
            hasAttachments: false,
            category: .otp
        )
        let incomingExtraction = ExtractionResult(
            id: "ext-live",
            messageId: "m-live-otp",
            accountId: "acc-qq",
            kind: .otp,
            data: .otp(OtpExtraction(code: "772819", serviceName: "腾讯云", expiresInSeconds: 300))
        )

        await mock.addIncomingMessage(incoming, extraction: incomingExtraction)
        await vm.handleCoreEvent(.messagesChanged(accountId: "acc-qq", folderId: "inbox-qq", messageIds: ["m-live-otp"]))
        await vm.handleCoreEvent(.extractionDetected(messageId: "m-live-otp", extraction: incomingExtraction))

        XCTAssertEqual(vm.unifiedCount, 5)
        XCTAssertEqual(vm.otpCount, 2)
        XCTAssertEqual(vm.extractionsByMessageId["m-live-otp"]?.kind, .otp)
        XCTAssertEqual(vm.messages.first?.id, "m-live-otp")
    }

    func testToggleReadAndSentFolderAndArchiveExclusion() async {
        let mock = MockCoreClient()
        let vm = InboxViewModel(coreClient: mock)
        await vm.loadInitial()

        await vm.selectMessage(id: "m1")
        XCTAssertTrue(vm.messages.first(where: { $0.id == "m1" })?.isRead == true)
        await vm.toggleReadSelected()
        XCTAssertTrue(vm.messages.first(where: { $0.id == "m1" })?.isRead == false)

        // Move m1 to Trash and verify it leaves Unified and appears in .trash
        await vm.moveSelectedToTrash()
        XCTAssertFalse(vm.filteredMessages.contains(where: { $0.id == "m1" }))
        await vm.selectView(.trash)
        XCTAssertTrue(vm.filteredMessages.contains(where: { $0.id == "m1" }))

        // Send a message and verify ReplyAll excludes own account
        await vm.selectView(.unified)
        let composeVM = ComposeViewModel(coreClient: mock)
        let detail = try? await mock.getMessage(messageId: "m2")
        if let detail {
            composeVM.openReplyAll(to: detail, accounts: vm.accounts)
            XCTAssertEqual(composeVM.toText, "ccsvc@message.cmbchina.com")
            XCTAssertFalse(composeVM.ccText.contains("1029384@qq.com"))
        } else {
            XCTFail("Expected detail for m2")
        }
    }
}
