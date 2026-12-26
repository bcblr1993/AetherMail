import XCTest
@testable import AetherMail

final class V2FeaturesTests: XCTestCase {
    func testSnoozeStorePersistenceAndDuePopping() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-snooze-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("snoozes.json")

        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let store1 = SnoozeStore(fileURL: fileURL)
        store1.snooze(SnoozeEntry(
            messageId: "m-due",
            originalFolderId: "acc:inbox",
            subject: "Due Reminder",
            remindAt: now.addingTimeInterval(-60)
        ))
        store1.snooze(SnoozeEntry(
            messageId: "m-later",
            originalFolderId: "acc:inbox",
            subject: "Future Reminder",
            remindAt: now.addingTimeInterval(3600)
        ))

        let store2 = SnoozeStore(fileURL: fileURL)
        XCTAssertEqual(store2.allEntries().count, 2)
        XCTAssertNotNil(store2.entry(for: "m-due"))

        let due = store2.popDueEntries(asOf: now)
        XCTAssertEqual(due.map(\.messageId), ["m-due"])
        XCTAssertEqual(store2.allEntries().map(\.messageId), ["m-later"])

        let store3 = SnoozeStore(fileURL: fileURL)
        XCTAssertEqual(store3.allEntries().map(\.messageId), ["m-later"])
    }

    func testSnoozePresetDatesAreInTheFuture() {
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        for preset in SnoozePreset.allCases {
            XCTAssertGreaterThan(preset.targetDate(from: base), base, "Preset \(preset) should be after base")
        }
    }

    @MainActor
    func testInboxViewModelSnoozeUnsnoozeAndDueResurface() async {
        let demo = DemoCoreClient()
        let store = SnoozeStore(fileURL: nil)
        let vm = InboxViewModel(coreClient: demo, snoozeStore: store)
        await vm.loadInitial()

        guard let first = vm.filteredMessages.first else {
            return XCTFail("Expected demo messages")
        }
        let targetId = first.id
        let futureDate = Date().addingTimeInterval(7200)

        await vm.snoozeMessage(id: targetId, until: futureDate)
        XCTAssertEqual(vm.snoozedCount, 1)
        XCTAssertFalse(vm.filteredMessages.contains(where: { $0.id == targetId }))

        await vm.selectView(.snoozed)
        XCTAssertEqual(vm.filteredMessages.map(\.id), [targetId])

        await vm.unsnoozeMessage(id: targetId)
        XCTAssertEqual(vm.snoozedCount, 0)

        await vm.selectView(.unified)
        XCTAssertTrue(vm.filteredMessages.contains(where: { $0.id == targetId }))

        // Test automatic due resurface
        let pastDate = Date().addingTimeInterval(-30)
        await vm.snoozeMessage(id: targetId, until: pastDate)
        XCTAssertEqual(vm.snoozedCount, 1)

        let resurfaced = await vm.processDueSnoozes()
        XCTAssertEqual(resurfaced.map(\.messageId), [targetId])
        XCTAssertEqual(vm.snoozedCount, 0)
        XCTAssertTrue(vm.filteredMessages.contains(where: { $0.id == targetId }))
    }

    func testAppearanceAndDensityPreferencesPersist() {
        let suiteName = "com.aethermail.v2prefs.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suiteName) else {
            return XCTFail("Unable to create suite UserDefaults")
        }
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = ReadingAndComposePreferences(defaults: defaults)
        XCTAssertEqual(prefs.appearanceMode, .system)
        XCTAssertEqual(prefs.listDensity, .comfortable)

        prefs.appearanceMode = .dark
        prefs.listDensity = .compact

        let reloaded = ReadingAndComposePreferences(defaults: defaults)
        XCTAssertEqual(reloaded.appearanceMode, .dark)
        XCTAssertEqual(reloaded.listDensity, .compact)
    }
}
