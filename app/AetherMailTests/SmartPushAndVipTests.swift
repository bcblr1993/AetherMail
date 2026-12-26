import XCTest
@testable import AetherMail

final class SmartPushAndVipTests: XCTestCase {
    @MainActor
    func testOvernightQuietHoursAndOtpVipBreakthrough() {
        let suite = "com.aethermail.push.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PushPreferencesStore(defaults: defaults)
        store.addVip("boss@company.com")
        store.addVip("@github.com")
        store.quietHoursEnabled = true
        store.quietStartHour = 22
        store.quietEndHour = 8
        store.allowOtpDuringQuietHours = true
        store.allowVipDuringQuietHours = true

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let lateNight = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 23, minute: 30))!
        let earlyMorning = cal.date(from: DateComponents(year: 2026, month: 12, day: 27, hour: 6, minute: 15))!
        let midday = cal.date(from: DateComponents(year: 2026, month: 12, day: 26, hour: 14, minute: 0))!

        XCTAssertTrue(store.isInQuietHours(at: lateNight, calendar: cal))
        XCTAssertTrue(store.isInQuietHours(at: earlyMorning, calendar: cal))
        XCTAssertFalse(store.isInQuietHours(at: midday, calendar: cal))

        // Ordinary mail suppressed during quiet hours
        XCTAssertEqual(
            store.evaluateNotification(accountId: "a1", senderEmail: "promo@shop.com", threadId: "t1", isOtp: false, at: lateNight, calendar: cal),
            .suppress(reason: "quiet-hours")
        )
        // OTP breaks through quiet hours with timeSensitive
        XCTAssertEqual(
            store.evaluateNotification(accountId: "a1", senderEmail: "noreply@bank.com", threadId: "t2", isOtp: true, at: lateNight, calendar: cal),
            .deliver(priority: .timeSensitive, isVip: false)
        )
        // VIP exact & domain match break through quiet hours
        XCTAssertEqual(
            store.evaluateNotification(accountId: "a1", senderEmail: "BOSS@company.com", threadId: "t3", isOtp: false, at: earlyMorning, calendar: cal),
            .deliver(priority: .timeSensitive, isVip: true)
        )
        XCTAssertEqual(
            store.evaluateNotification(accountId: "a1", senderEmail: "notifications@github.com", threadId: "t4", isOtp: false, at: lateNight, calendar: cal),
            .deliver(priority: .timeSensitive, isVip: true)
        )
        // Midday ordinary mail delivers normally
        XCTAssertEqual(
            store.evaluateNotification(accountId: "a1", senderEmail: "friend@example.com", threadId: "t5", isOtp: false, at: midday, calendar: cal),
            .deliver(priority: .active, isVip: false)
        )
    }

    @MainActor
    func testAccountMuteThreadMuteAndVipOnlyMode() {
        let suite = "com.aethermail.push2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PushPreferencesStore(defaults: defaults)
        store.setAccountMuted("acc-noisy", muted: true)
        store.toggleThreadMuted("thread-spam")
        store.addVip("ceo@company.com")

        XCTAssertEqual(
            store.evaluateNotification(accountId: "acc-noisy", senderEmail: "anyone@x.com", threadId: "t1", isOtp: false),
            .suppress(reason: "muted-account")
        )
        XCTAssertEqual(
            store.evaluateNotification(accountId: "acc-ok", senderEmail: "anyone@x.com", threadId: "thread-spam", isOtp: false),
            .suppress(reason: "muted-thread")
        )

        store.vipOnlyNotifications = true
        XCTAssertEqual(
            store.evaluateNotification(accountId: "acc-ok", senderEmail: "other@x.com", threadId: "t2", isOtp: false),
            .suppress(reason: "vip-only")
        )
        XCTAssertEqual(
            store.evaluateNotification(accountId: "acc-ok", senderEmail: "ceo@company.com", threadId: "t3", isOtp: false),
            .deliver(priority: .timeSensitive, isVip: true)
        )
    }

    func testSyncedPreferencesBackwardCompatibleDecoding() throws {
        // Simulates a v2.1.0 vault payload without the new v2.2.0 push fields
        let legacyJSON = """
        {
          "syncIntervalSeconds": 300,
          "historySyncDays": 90,
          "idlePushEnabled": true,
          "lowPowerAdaptiveEnabled": true,
          "notificationsEnabled": true,
          "appearanceModeRaw": "dark",
          "listDensityRaw": "compact",
          "readingZoomScale": 1.1,
          "isSignatureEnabled": false,
          "signatureText": "",
          "launchSilentlyAtLogin": true,
          "keepRunningInMenuBarOnClose": true,
          "autoCheckOnLaunch": true,
          "feedURLString": "",
          "gmailOAuthClientId": "",
          "outlookOAuthClientId": ""
        }
        """
        let decoded = try CoreJSON.makeDecoder().decode(SyncedPreferences.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.syncIntervalSeconds, 300)
        XCTAssertEqual(decoded.vipSenders, [])
        XCTAssertFalse(decoded.quietHoursEnabled)
        XCTAssertTrue(decoded.allowOtpDuringQuietHours)
    }
}
