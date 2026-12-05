import XCTest
@testable import AetherMail

@MainActor
final class ComposeViewModelTests: XCTestCase {
    func testAccountSelectionAndDraftAutosave() async {
        let mock = MockCoreClient()
        let draftStore = InMemoryDraftStorage()
        let vm = ComposeViewModel(coreClient: mock, draftStorage: draftStore)

        vm.open(accounts: SampleFixtures.allAccounts)
        XCTAssertTrue(vm.isPresented)
        XCTAssertEqual(vm.selectedAccountId, "acc-gmail")

        vm.selectAccount(id: "acc-qq")
        XCTAssertEqual(vm.selectedAccountId, "acc-qq")

        vm.updateDraft(
            to: "alice@example.com, bob@example.com",
            subject: "测试主题",
            body: "邮件正文内容"
        )
        XCTAssertTrue(vm.isDraftDirty)

        await vm.saveDraftNow()
        XCTAssertFalse(vm.isDraftDirty)
        XCTAssertNotNil(vm.lastDraftSavedAt)

        let saved = await draftStore.loadDraft()
        XCTAssertEqual(saved?.accountId, "acc-qq")
        XCTAssertEqual(saved?.subject, "测试主题")
        XCTAssertEqual(saved?.bodyText, "邮件正文内容")
    }

    func testAttachmentAddAndRemoveAndValidation() {
        let mock = MockCoreClient()
        let vm = ComposeViewModel(coreClient: mock)
        vm.open(accounts: SampleFixtures.allAccounts)

        // Empty recipient should report validation error
        XCTAssertNotNil(vm.validationError())

        vm.updateDraft(to: "team@aethermail.dev", subject: "Release Checklist", body: "Attached.")
        XCTAssertNil(vm.validationError())

        let payload = Data("invoice-bytes".utf8)
        vm.addAttachment(filename: "invoice.pdf", contentType: "application/pdf", data: payload)
        vm.addAttachment(filename: "notes.txt", contentType: "text/plain", data: Data("hello".utf8))
        XCTAssertEqual(vm.attachments.count, 2)
        XCTAssertEqual(vm.attachments.first?.filename, "invoice.pdf")
        XCTAssertEqual(vm.attachments.first?.dataBase64, payload.base64EncodedString())

        vm.removeAttachment(at: 0)
        XCTAssertEqual(vm.attachments.count, 1)
        XCTAssertEqual(vm.attachments.first?.filename, "notes.txt")
    }

    func testFiveSecondUndoSendCancellationBeforeDispatch() async throws {
        let mock = MockCoreClient()
        let vm = ComposeViewModel(
            coreClient: mock,
            undoDelaySeconds: 5,
            tickNanoseconds: 30_000_000 // fast ticks for deterministic unit test
        )
        vm.open(accounts: SampleFixtures.allAccounts)
        vm.updateDraft(to: "partner@example.com", subject: "合同确认", body: "请查收")

        vm.queueSend { _ in
            .password(username: "alex@gmail.com", secret: "app-secret")
        }

        XCTAssertTrue(vm.isPendingUndoSend)
        XCTAssertEqual(vm.undoRemainingSeconds, 5)
        XCTAssertFalse(vm.didDispatchSend)

        // Wait 1 tick then cancel before 5-tick countdown completes
        try await Task.sleep(nanoseconds: 45_000_000)
        vm.cancelUndoSend()

        XCTAssertFalse(vm.isPendingUndoSend)
        XCTAssertEqual(vm.undoRemainingSeconds, 0)

        // Wait past full countdown duration to ensure send stays cancelled
        try await Task.sleep(nanoseconds: 180_000_000)
        XCTAssertFalse(vm.didDispatchSend)
        let sent = await mock.sentMessages
        XCTAssertTrue(sent.isEmpty, "Cancelled undo-send must never dispatch RPC")
    }

    func testUndoSendDispatchesAfterCountdownCompletes() async throws {
        let mock = MockCoreClient()
        let vm = ComposeViewModel(
            coreClient: mock,
            undoDelaySeconds: 3,
            tickNanoseconds: 25_000_000
        )
        vm.open(accounts: SampleFixtures.allAccounts)
        vm.updateDraft(to: "partner@example.com", subject: "自动发送测试", body: "正文")

        vm.queueSend { _ in
            .oauth2(accessToken: "tok", refreshToken: nil, expiresAt: nil, scope: nil)
        }

        try await Task.sleep(nanoseconds: 140_000_000)

        XCTAssertFalse(vm.isPendingUndoSend)
        XCTAssertTrue(vm.didDispatchSend)
        let sent = await mock.sentMessages
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.first?.0.subject, "自动发送测试")
        XCTAssertEqual(sent.first?.0.to.map(\.address), ["partner@example.com"])
    }

    func testReplyAndForwardQuotingSetsSubjectHeadersAndQuotedBody() {
        let mock = MockCoreClient()
        let vm = ComposeViewModel(coreClient: mock)
        let original = MessageDetail(
            summary: MessageSummary(
                id: "m-orig",
                accountId: "acc-qq",
                folderId: "inbox-qq",
                messageIdHeader: "<orig-123@cmbchina.com>",
                subject: "招商银行11月电子账单",
                from: EmailAddress(name: "招商银行", address: "ccsvc@message.cmbchina.com"),
                to: [EmailAddress(address: "1029384@qq.com")],
                snippet: "本期应还 ¥4,280.50",
                receivedAt: SampleFixtures.now
            ),
            textBody: "本期应还金额：¥4,280.50"
        )

        vm.openReply(to: original, accounts: SampleFixtures.allAccounts)
        XCTAssertTrue(vm.isPresented)
        XCTAssertEqual(vm.selectedAccountId, "acc-qq")
        XCTAssertEqual(vm.toText, "ccsvc@message.cmbchina.com")
        XCTAssertEqual(vm.subject, "Re: 招商银行11月电子账单")
        XCTAssertEqual(vm.inReplyTo, "<orig-123@cmbchina.com>")
        XCTAssertEqual(vm.references, ["<orig-123@cmbchina.com>"])
        XCTAssertTrue(vm.bodyText.contains("本期应还金额：¥4,280.50"))

        vm.openForward(original: original, accounts: SampleFixtures.allAccounts)
        XCTAssertTrue(vm.isPresented)
        XCTAssertEqual(vm.toText, "")
        XCTAssertEqual(vm.subject, "Fwd: 招商银行11月电子账单")
        XCTAssertNil(vm.inReplyTo)
        XCTAssertTrue(vm.bodyText.contains("ccsvc@message.cmbchina.com"))
        XCTAssertTrue(vm.bodyText.contains("本期应还金额：¥4,280.50"))
    }

    func testFileDraftStorageRoundtripAndClear() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-draft-test-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let draftFile = dir.appendingPathComponent("draft.json")
        let storage = FileDraftStorage(fileURL: draftFile)
        let draft = ComposeDraft(
            accountId: "acc-qq",
            toText: "dest@qq.com",
            ccText: "cc@qq.com",
            subject: "持久化草稿",
            bodyText: "草稿正文",
            attachments: []
        )
        await storage.saveDraft(draft)
        let loaded = await storage.loadDraft()
        XCTAssertEqual(loaded?.subject, "持久化草稿")
        XCTAssertEqual(loaded?.ccText, "cc@qq.com")

        await storage.clearDraft()
        let afterClear = await storage.loadDraft()
        XCTAssertNil(afterClear)
    }
}
