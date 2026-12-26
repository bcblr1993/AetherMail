import XCTest
@testable import AetherMail

final class ScheduledSendAndTemplatesTests: XCTestCase {
    func testScheduledSendStorePersistenceDueAndErrorTracking() {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-schedsend-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let url = tmpDir.appendingPathComponent("scheduled-sends.json")

        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let dueMsg = ComposeMessage(
            accountId: "acc-1",
            to: [EmailAddress(address: "alice@example.com")],
            subject: "Morning Report",
            textBody: "Attached."
        )
        let laterMsg = ComposeMessage(
            accountId: "acc-1",
            to: [EmailAddress(address: "bob@example.com")],
            subject: "Next Week",
            textBody: "See you Monday."
        )

        let store1 = ScheduledSendStore(fileURL: url)
        let itemDue = ScheduledSendItem(id: "s-due", compose: dueMsg, scheduledAt: now.addingTimeInterval(-10))
        let itemLater = ScheduledSendItem(id: "s-later", compose: laterMsg, scheduledAt: now.addingTimeInterval(7200))
        store1.enqueue(itemDue)
        store1.enqueue(itemLater)

        let store2 = ScheduledSendStore(fileURL: url)
        XCTAssertEqual(store2.allItems().count, 2)
        XCTAssertEqual(store2.dueItems(asOf: now).map(\.id), ["s-due"])

        store2.markError(id: "s-due", error: "Network offline")
        XCTAssertEqual(store2.allItems().first(where: { $0.id == "s-due" })?.lastError, "Network offline")

        let removed = store2.remove(id: "s-due")
        XCTAssertEqual(removed?.compose.subject, "Morning Report")

        let store3 = ScheduledSendStore(fileURL: url)
        XCTAssertEqual(store3.allItems().map(\.id), ["s-later"])
    }

    func testCustomReplyTemplatesPersistenceAndVaultRoundTrip() throws {
        let suite = "com.aethermail.templates.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefs = ReadingAndComposePreferences(defaults: defaults)
        XCTAssertEqual(prefs.customTemplates.count, 4)

        prefs.addTemplate(title: "合同已签", body: "您好，合同已签署并扫描回传，请查收。")
        XCTAssertEqual(prefs.customTemplates.count, 5)
        let addedId = try XCTUnwrap(prefs.customTemplates.last?.id)

        let reloaded = ReadingAndComposePreferences(defaults: defaults)
        XCTAssertTrue(reloaded.customTemplates.contains(where: { $0.title == "合同已签" }))

        // Verify iCloud encrypted vault round-trip preserves custom templates
        let key = VaultCrypto.generateMasterKey()
        let payload = SyncVaultPayload(
            preferences: SyncedPreferences(customTemplates: reloaded.customTemplates)
        )
        let env = try VaultCrypto.seal(payload: payload, keyData: key)
        let opened = try VaultCrypto.open(envelope: env, keyData: key)
        XCTAssertEqual(opened.preferences.customTemplates?.count, 5)
        XCTAssertTrue(opened.preferences.customTemplates?.contains(where: { $0.title == "合同已签" }) == true)

        reloaded.removeTemplate(id: addedId)
        XCTAssertEqual(reloaded.customTemplates.count, 4)
    }
}
