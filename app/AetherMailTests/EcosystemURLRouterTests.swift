import XCTest
@testable import AetherMail

final class EcosystemURLRouterTests: XCTestCase {
    func testParseRFC6068MailtoWithUnicodeAndMultipleRecipients() throws {
        let url = try XCTUnwrap(URL(string: "mailto:alice@example.com,bob@example.com?cc=team@example.com&bcc=audit@example.com&subject=%E9%A1%B9%E7%9B%AE%E8%BF%9B%E5%BA%A6%E6%B1%87%E6%8A%A5&body=%E6%82%A8%E5%A5%BD%EF%BC%8C%E8%AF%B7%E6%9F%A5%E6%94%B6%E9%99%84%E4%BB%B6"))
        let action = MailURLRouter.parse(url)
        XCTAssertEqual(
            action,
            .compose(
                to: "alice@example.com, bob@example.com",
                cc: "team@example.com",
                bcc: "audit@example.com",
                subject: "项目进度汇报",
                body: "您好，请查收附件"
            )
        )
    }

    func testParseAetherMailDeepLinks() throws {
        let composeURL = try XCTUnwrap(URL(string: "aethermail://compose?to=dev@aethermail.app&subject=Hello&body=World"))
        XCTAssertEqual(
            MailURLRouter.parse(composeURL),
            .compose(to: "dev@aethermail.app", cc: "", bcc: "", subject: "Hello", body: "World")
        )

        let searchURL = try XCTUnwrap(URL(string: "aethermail://search?q=%E5%8F%91%E7%A5%A8"))
        XCTAssertEqual(MailURLRouter.parse(searchURL), .search(query: "发票"))

        let msgURL = try XCTUnwrap(URL(string: "aethermail://message/msg-12345"))
        XCTAssertEqual(MailURLRouter.parse(msgURL), .openMessage(messageId: "msg-12345"))

        let syncURL = try XCTUnwrap(URL(string: "aethermail://sync"))
        XCTAssertEqual(MailURLRouter.parse(syncURL), .syncAll)

        let unknownURL = try XCTUnwrap(URL(string: "https://example.com"))
        XCTAssertNil(MailURLRouter.parse(unknownURL))
    }

    @MainActor
    func testComposeViewModelOpenPrefilledSetsBccAndSignature() {
        let suite = "com.aethermail.composeprefill.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = ReadingAndComposePreferences(defaults: defaults)
        prefs.isSignatureEnabled = true
        prefs.signatureText = "Best, Alex"

        let vm = ComposeViewModel(coreClient: DemoCoreClient(), preferences: prefs)
        let acc = AccountConfig(id: "acc-1", email: "alex@example.com", provider: .gmail, authKind: .appPassword)
        vm.openPrefilled(
            accounts: [acc],
            to: "dest@example.com",
            cc: "cc@example.com",
            bcc: "bcc@example.com",
            subject: "Quick Sync",
            body: "Hi there"
        )
        XCTAssertTrue(vm.isPresented)
        XCTAssertEqual(vm.toText, "dest@example.com")
        XCTAssertEqual(vm.ccText, "cc@example.com")
        XCTAssertEqual(vm.bccText, "bcc@example.com")
        XCTAssertTrue(vm.showBccField)
        XCTAssertEqual(vm.subject, "Quick Sync")
        XCTAssertTrue(vm.bodyText.contains("Hi there"))
        XCTAssertTrue(vm.bodyText.contains("Best, Alex"))
    }
}
