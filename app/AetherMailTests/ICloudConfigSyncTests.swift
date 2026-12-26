import XCTest
@testable import AetherMail

final class ICloudConfigSyncTests: XCTestCase {
    func testAES256GCMRoundTripAndTamperDetection() throws {
        let key = VaultCrypto.generateMasterKey()
        let formatted = VaultCrypto.formatRecoveryKey(key)
        XCTAssertTrue(formatted.hasPrefix("AMVK-"))
        XCTAssertEqual(VaultCrypto.parseRecoveryKey(formatted), key)
        XCTAssertEqual(VaultCrypto.parseRecoveryKey(formatted.lowercased().replacingOccurrences(of: "-", with: " ")), key)

        let payload = SyncVaultPayload(
            deviceName: "Test-MacBook",
            appVersion: "2.1.0",
            accounts: [
                SyncedAccountEntry(
                    config: AccountConfig(
                        id: "acc-1",
                        email: "user@qq.com",
                        displayName: "主力 QQ",
                        provider: .qq,
                        authKind: .appPassword
                    ),
                    password: "super-secret-auth-code"
                )
            ],
            rules: [],
            snoozes: [
                SnoozeEntry(
                    messageId: "m-1",
                    originalFolderId: "acc-1:INBOX",
                    subject: "Invoice",
                    remindAt: Date(timeIntervalSince1970: 1_790_000_000)
                )
            ],
            preferences: SyncedPreferences(
                syncIntervalSeconds: 300,
                historySyncDays: 30,
                appearanceModeRaw: AppAppearanceMode.dark.rawValue,
                listDensityRaw: MailListDensity.compact.rawValue,
                readingZoomScale: 1.15,
                isSignatureEnabled: true,
                signatureText: "Best,\nAlex"
            )
        )

        let envelope = try VaultCrypto.seal(payload: payload, keyData: key)
        XCTAssertEqual(envelope.magic, EncryptedVaultEnvelope.expectedMagic)
        XCTAssertEqual(envelope.accountCount, 1)
        XCTAssertEqual(envelope.snoozeCount, 1)
        // Sensitive strings must NOT appear in plaintext inside ciphertext/envelope JSON
        let rawEnvelopeJSON = String(data: try CoreJSON.makeEncoder().encode(envelope), encoding: .utf8) ?? ""
        XCTAssertFalse(rawEnvelopeJSON.contains("super-secret-auth-code"))
        XCTAssertFalse(rawEnvelopeJSON.contains("user@qq.com"))

        let decrypted = try VaultCrypto.open(envelope: envelope, keyData: key)
        XCTAssertEqual(decrypted.accounts.first?.password, "super-secret-auth-code")
        XCTAssertEqual(decrypted.preferences.signatureText, "Best,\nAlex")
        XCTAssertEqual(decrypted.snoozes.count, 1)

        // Tampering with ciphertext must fail GCM authentication
        var tampered = envelope
        var ctBytes = Data(base64Encoded: envelope.ciphertextBase64)!
        ctBytes[0] ^= 0xFF
        tampered.ciphertextBase64 = ctBytes.base64EncodedString()
        XCTAssertThrowsError(try VaultCrypto.open(envelope: tampered, keyData: key)) { err in
            XCTAssertEqual(err as? VaultSyncError, .decryptionFailed)
        }
    }

    @MainActor
    func testPassphraseEncryptionAndNewMacRecovery() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-vault-pass-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let vaultURL = tmpDir.appendingPathComponent("sync-vault.aethervault")
        let suiteA = "com.aethermail.vaultA.\(UUID().uuidString)"
        let suiteB = "com.aethermail.vaultB.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let keyStoreA = InMemoryVaultKeyStore()
        let serviceA = ICloudConfigSyncService(vaultFileURL: vaultURL, keyStore: keyStoreA, defaults: defaultsA)
        let payload = SyncVaultPayload(
            deviceName: "Mac-A",
            accounts: [
                SyncedAccountEntry(
                    config: AccountConfig(id: "acc-gmail", email: "alex@gmail.com", provider: .gmail, authKind: .appPassword),
                    password: "abcd efgh ijkl mnop"
                )
            ]
        )

        try serviceA.configureCustomPassphrase("MyStrongSyncPass!2026", payload: payload)
        XCTAssertTrue(serviceA.usesCustomPassphrase)
        XCTAssertTrue(serviceA.canAutoDecrypt)

        // Simulate brand-new Mac B with empty Keychain
        let keyStoreB = InMemoryVaultKeyStore()
        let serviceB = ICloudConfigSyncService(vaultFileURL: vaultURL, keyStore: keyStoreB, defaults: defaultsB)
        XCTAssertNotNil(serviceB.remoteVaultSummary)
        XCTAssertFalse(serviceB.canAutoDecrypt)

        // Wrong passphrase must fail
        XCTAssertThrowsError(try serviceB.restorePayload(passphraseOrRecoveryKey: "WrongPass")) { err in
            XCTAssertEqual(err as? VaultSyncError, .decryptionFailed)
        }

        // Correct passphrase decrypts AND caches key in Mac B's Keychain for future automatic decryption!
        let restored = try serviceB.restorePayload(passphraseOrRecoveryKey: "MyStrongSyncPass!2026")
        XCTAssertEqual(restored.accounts.first?.config.email, "alex@gmail.com")
        XCTAssertEqual(restored.accounts.first?.password, "abcd efgh ijkl mnop")
        XCTAssertTrue(serviceB.canAutoDecrypt)

        // Subsequent automatic decrypt needs no passphrase
        let autoRestored = try serviceB.restorePayload()
        XCTAssertEqual(autoRestored.accounts.first?.config.id, "acc-gmail")
    }

    @MainActor
    func testUninstallAndReinstallAutoDecryptRestoresFullConfig() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-reinstall-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let vaultURL = tmpDir.appendingPathComponent("sync-vault.aethervault")
        let suiteBefore = "com.aethermail.before.\(UUID().uuidString)"
        let suiteAfter = "com.aethermail.after.\(UUID().uuidString)"
        let defaultsBefore = UserDefaults(suiteName: suiteBefore)!
        let defaultsAfter = UserDefaults(suiteName: suiteAfter)!
        defer {
            defaultsBefore.removePersistentDomain(forName: suiteBefore)
            defaultsAfter.removePersistentDomain(forName: suiteAfter)
        }

        // Keychain persists across app uninstall/reinstall on macOS!
        let persistedKeychain = InMemoryVaultKeyStore()

        // 1. User configures app and backs up to iCloud
        let syncBefore = ICloudConfigSyncService(vaultFileURL: vaultURL, keyStore: persistedKeychain, defaults: defaultsBefore)
        let originalPayload = SyncVaultPayload(
            deviceName: "Work-Mac",
            accounts: [
                SyncedAccountEntry(
                    config: AccountConfig(id: "acc-1", email: "me@icloud.com", displayName: "iCloud", provider: .icloud, authKind: .appPassword),
                    password: "xxxx-yyyy-zzzz-wwww"
                )
            ],
            preferences: SyncedPreferences(
                syncIntervalSeconds: 60,
                appearanceModeRaw: AppAppearanceMode.light.rawValue,
                listDensityRaw: MailListDensity.compact.rawValue,
                isSignatureEnabled: true,
                signatureText: "Sent from AetherMail"
            )
        )
        try syncBefore.backupNow(payload: originalPayload)

        // 2. App is uninstalled (defaults wiped), then reinstalled with empty local DB but same macOS Keychain
        let syncAfter = ICloudConfigSyncService(vaultFileURL: vaultURL, keyStore: persistedKeychain, defaults: defaultsAfter)
        XCTAssertEqual(syncAfter.remoteVaultSummary?.accountCount, 1)
        XCTAssertTrue(syncAfter.canAutoDecrypt, "Master key in Keychain must allow automatic zero-prompt decryption after reinstall")

        let restored = try syncAfter.restorePayload()
        XCTAssertEqual(restored.accounts.count, 1)
        XCTAssertEqual(restored.accounts.first?.config.email, "me@icloud.com")
        XCTAssertEqual(restored.accounts.first?.password, "xxxx-yyyy-zzzz-wwww")
        XCTAssertEqual(restored.preferences.syncIntervalSeconds, 60)
        XCTAssertEqual(restored.preferences.listDensityRaw, MailListDensity.compact.rawValue)
        XCTAssertEqual(restored.preferences.signatureText, "Sent from AetherMail")
    }
}
