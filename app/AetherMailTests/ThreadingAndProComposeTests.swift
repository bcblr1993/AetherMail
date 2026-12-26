import XCTest
@testable import AetherMail

@MainActor
final class ThreadingAndProComposeTests: XCTestCase {
    func testSignatureAutoAppendBccValidationAndSnippets() {
        let suite = "com.aethermail.tests.prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let prefs = ReadingAndComposePreferences(defaults: defaults)
        prefs.isSignatureEnabled = true
        prefs.signatureText = "Best,\nAlex"

        let mock = MockCoreClient()
        let composeVM = ComposeViewModel(coreClient: mock, preferences: prefs)
        composeVM.open(accounts: DemoSeedData.accounts)

        XCTAssertTrue(composeVM.bodyText.contains("--\nBest,\nAlex"))

        composeVM.updateDraft(to: "team@example.com", bcc: "invalid-bcc")
        XCTAssertEqual(composeVM.validationError(), "请输入有效的密送邮箱地址")

        composeVM.updateDraft(bcc: "audit@example.com")
        XCTAssertNil(composeVM.validationError())

        composeVM.insertSnippet("收到，谢谢！")
        XCTAssertTrue(composeVM.bodyText.hasPrefix("收到，谢谢！"))
    }

    func testReadingZoomClampingAndPersistence() {
        let suite = "com.aethermail.tests.zoom.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        let prefs = ReadingAndComposePreferences(defaults: defaults)
        XCTAssertEqual(prefs.readingZoomScale, 1.0, accuracy: 0.001)

        prefs.readingZoomScale = 2.5
        XCTAssertEqual(prefs.readingZoomScale, ReadingAndComposePreferences.maxZoom, accuracy: 0.001)

        prefs.readingZoomScale = 0.2
        XCTAssertEqual(prefs.readingZoomScale, ReadingAndComposePreferences.minZoom, accuracy: 0.001)
    }

    func testRealCoreListThreadMessagesRPC() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-thread-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: false))
        let empty = try await client.listThreadMessages(threadId: "nonexistent-thread")
        XCTAssertTrue(empty.isEmpty)
    }
}
