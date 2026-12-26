import CommonCrypto
import CryptoKit
import Foundation
import Observation
import Security

// MARK: - Vault Data Models

public struct SyncedAccountEntry: Codable, Equatable, Sendable {
    public var config: AccountConfig
    public var password: String?
    public var oauthTokens: OAuthTokens?

    public init(config: AccountConfig, password: String? = nil, oauthTokens: OAuthTokens? = nil) {
        self.config = config
        self.password = password
        self.oauthTokens = oauthTokens
    }
}

public struct SyncedPreferences: Codable, Equatable, Sendable {
    public var syncIntervalSeconds: Int
    public var historySyncDays: Int
    public var idlePushEnabled: Bool
    public var lowPowerAdaptiveEnabled: Bool
    public var notificationsEnabled: Bool
    public var appearanceModeRaw: String
    public var listDensityRaw: String
    public var readingZoomScale: Double
    public var isSignatureEnabled: Bool
    public var signatureText: String
    public var launchSilentlyAtLogin: Bool
    public var keepRunningInMenuBarOnClose: Bool
    public var autoCheckOnLaunch: Bool
    public var feedURLString: String
    public var gmailOAuthClientId: String
    public var outlookOAuthClientId: String
    public var vipSenders: [String]
    public var mutedAccountIds: [String]
    public var quietHoursEnabled: Bool
    public var quietStartHour: Int
    public var quietEndHour: Int
    public var allowOtpDuringQuietHours: Bool
    public var allowVipDuringQuietHours: Bool
    public var vipOnlyNotifications: Bool
    public var customTemplates: [ReplyTemplate]?

    public init(
        syncIntervalSeconds: Int = 180,
        historySyncDays: Int = 365,
        idlePushEnabled: Bool = true,
        lowPowerAdaptiveEnabled: Bool = true,
        notificationsEnabled: Bool = true,
        appearanceModeRaw: String = AppAppearanceMode.system.rawValue,
        listDensityRaw: String = MailListDensity.comfortable.rawValue,
        readingZoomScale: Double = 1.0,
        isSignatureEnabled: Bool = false,
        signatureText: String = "",
        launchSilentlyAtLogin: Bool = true,
        keepRunningInMenuBarOnClose: Bool = true,
        autoCheckOnLaunch: Bool = true,
        feedURLString: String = "",
        gmailOAuthClientId: String = "",
        outlookOAuthClientId: String = "",
        vipSenders: [String] = [],
        mutedAccountIds: [String] = [],
        quietHoursEnabled: Bool = false,
        quietStartHour: Int = 22,
        quietEndHour: Int = 8,
        allowOtpDuringQuietHours: Bool = true,
        allowVipDuringQuietHours: Bool = true,
        vipOnlyNotifications: Bool = false,
        customTemplates: [ReplyTemplate]? = nil
    ) {
        self.syncIntervalSeconds = syncIntervalSeconds
        self.historySyncDays = historySyncDays
        self.idlePushEnabled = idlePushEnabled
        self.lowPowerAdaptiveEnabled = lowPowerAdaptiveEnabled
        self.notificationsEnabled = notificationsEnabled
        self.appearanceModeRaw = appearanceModeRaw
        self.listDensityRaw = listDensityRaw
        self.readingZoomScale = readingZoomScale
        self.isSignatureEnabled = isSignatureEnabled
        self.signatureText = signatureText
        self.launchSilentlyAtLogin = launchSilentlyAtLogin
        self.keepRunningInMenuBarOnClose = keepRunningInMenuBarOnClose
        self.autoCheckOnLaunch = autoCheckOnLaunch
        self.feedURLString = feedURLString
        self.gmailOAuthClientId = gmailOAuthClientId
        self.outlookOAuthClientId = outlookOAuthClientId
        self.vipSenders = vipSenders
        self.mutedAccountIds = mutedAccountIds
        self.quietHoursEnabled = quietHoursEnabled
        self.quietStartHour = quietStartHour
        self.quietEndHour = quietEndHour
        self.allowOtpDuringQuietHours = allowOtpDuringQuietHours
        self.allowVipDuringQuietHours = allowVipDuringQuietHours
        self.vipOnlyNotifications = vipOnlyNotifications
        self.customTemplates = customTemplates
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.syncIntervalSeconds = try c.decodeIfPresent(Int.self, forKey: .syncIntervalSeconds) ?? 180
        self.historySyncDays = try c.decodeIfPresent(Int.self, forKey: .historySyncDays) ?? 365
        self.idlePushEnabled = try c.decodeIfPresent(Bool.self, forKey: .idlePushEnabled) ?? true
        self.lowPowerAdaptiveEnabled = try c.decodeIfPresent(Bool.self, forKey: .lowPowerAdaptiveEnabled) ?? true
        self.notificationsEnabled = try c.decodeIfPresent(Bool.self, forKey: .notificationsEnabled) ?? true
        self.appearanceModeRaw = try c.decodeIfPresent(String.self, forKey: .appearanceModeRaw) ?? AppAppearanceMode.system.rawValue
        self.listDensityRaw = try c.decodeIfPresent(String.self, forKey: .listDensityRaw) ?? MailListDensity.comfortable.rawValue
        self.readingZoomScale = try c.decodeIfPresent(Double.self, forKey: .readingZoomScale) ?? 1.0
        self.isSignatureEnabled = try c.decodeIfPresent(Bool.self, forKey: .isSignatureEnabled) ?? false
        self.signatureText = try c.decodeIfPresent(String.self, forKey: .signatureText) ?? ""
        self.launchSilentlyAtLogin = try c.decodeIfPresent(Bool.self, forKey: .launchSilentlyAtLogin) ?? true
        self.keepRunningInMenuBarOnClose = try c.decodeIfPresent(Bool.self, forKey: .keepRunningInMenuBarOnClose) ?? true
        self.autoCheckOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .autoCheckOnLaunch) ?? true
        self.feedURLString = try c.decodeIfPresent(String.self, forKey: .feedURLString) ?? ""
        self.gmailOAuthClientId = try c.decodeIfPresent(String.self, forKey: .gmailOAuthClientId) ?? ""
        self.outlookOAuthClientId = try c.decodeIfPresent(String.self, forKey: .outlookOAuthClientId) ?? ""
        self.vipSenders = try c.decodeIfPresent([String].self, forKey: .vipSenders) ?? []
        self.mutedAccountIds = try c.decodeIfPresent([String].self, forKey: .mutedAccountIds) ?? []
        self.quietHoursEnabled = try c.decodeIfPresent(Bool.self, forKey: .quietHoursEnabled) ?? false
        self.quietStartHour = try c.decodeIfPresent(Int.self, forKey: .quietStartHour) ?? 22
        self.quietEndHour = try c.decodeIfPresent(Int.self, forKey: .quietEndHour) ?? 8
        self.allowOtpDuringQuietHours = try c.decodeIfPresent(Bool.self, forKey: .allowOtpDuringQuietHours) ?? true
        self.allowVipDuringQuietHours = try c.decodeIfPresent(Bool.self, forKey: .allowVipDuringQuietHours) ?? true
        self.vipOnlyNotifications = try c.decodeIfPresent(Bool.self, forKey: .vipOnlyNotifications) ?? false
        self.customTemplates = try c.decodeIfPresent([ReplyTemplate].self, forKey: .customTemplates)
    }
}

public struct SyncVaultPayload: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1

    public var schemaVersion: Int
    public var exportedAt: Date
    public var deviceName: String
    public var appVersion: String
    public var accounts: [SyncedAccountEntry]
    public var rules: [RuleDefinition]
    public var snoozes: [SnoozeEntry]
    public var preferences: SyncedPreferences

    public init(
        schemaVersion: Int = SyncVaultPayload.currentSchemaVersion,
        exportedAt: Date = Date(),
        deviceName: String = Host.current().localizedName ?? "Mac",
        appVersion: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "2.1.0",
        accounts: [SyncedAccountEntry] = [],
        rules: [RuleDefinition] = [],
        snoozes: [SnoozeEntry] = [],
        preferences: SyncedPreferences = SyncedPreferences()
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.deviceName = deviceName
        self.appVersion = appVersion
        self.accounts = accounts
        self.rules = rules
        self.snoozes = snoozes
        self.preferences = preferences
    }
}

public enum VaultKDFKind: String, Codable, Equatable, Sendable {
    case keychainRaw = "keychain-raw"
    case pbkdf2Sha256 = "pbkdf2-sha256"
}

public struct EncryptedVaultEnvelope: Codable, Equatable, Sendable {
    public static let expectedMagic = "AETHERMAIL_VAULT_V1"

    public var magic: String
    public var kdf: VaultKDFKind
    public var iterations: Int
    public var saltBase64: String?
    public var nonceBase64: String
    public var ciphertextBase64: String
    public var tagBase64: String
    public var updatedAt: Date
    public var deviceName: String
    public var accountCount: Int
    public var ruleCount: Int
    public var snoozeCount: Int

    public var summary: VaultSummary {
        VaultSummary(
            updatedAt: updatedAt,
            deviceName: deviceName,
            accountCount: accountCount,
            ruleCount: ruleCount,
            snoozeCount: snoozeCount,
            kdf: kdf
        )
    }
}

public struct VaultSummary: Equatable, Sendable {
    public let updatedAt: Date
    public let deviceName: String
    public let accountCount: Int
    public let ruleCount: Int
    public let snoozeCount: Int
    public let kdf: VaultKDFKind
}

public enum VaultSyncError: Error, LocalizedError, Equatable, Sendable {
    case iCloudDriveUnavailable
    case vaultNotFound
    case invalidEnvelopeFormat
    case missingMasterKey
    case invalidRecoveryKeyOrPassphrase
    case decryptionFailed
    case keyDerivationFailed
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .iCloudDriveUnavailable:
            return "未检测到已登录的 iCloud 云盘，请先在「系统设置 → Apple 账户 → iCloud 云盘」中开启"
        case .vaultNotFound:
            return "未在 iCloud 中找到加密配置备份"
        case .invalidEnvelopeFormat:
            return "加密备份文件格式无效或已损坏"
        case .missingMasterKey:
            return "当前设备钥匙串中未找到解密密钥，请输入同步口令或恢复密钥"
        case .invalidRecoveryKeyOrPassphrase:
            return "恢复密钥格式不正确或口令为空"
        case .decryptionFailed:
            return "解密失败：密钥/口令不匹配或备份数据已被篡改"
        case .keyDerivationFailed:
            return "口令密钥派生失败"
        case let .ioFailed(msg):
            return "读写同步文件失败：\(msg)"
        }
    }
}

// MARK: - AES-256-GCM + PBKDF2-SHA256 Cryptography

public enum VaultCrypto {
    public static let defaultPBKDF2Iterations = 200_000
    private static let aad = Data(EncryptedVaultEnvelope.expectedMagic.utf8)

    public static func generateMasterKey() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func generateSalt(byteCount: Int = 32) -> Data {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return Data(bytes)
    }

    public static func formatRecoveryKey(_ keyData: Data) -> String {
        let hex = keyData.map { String(format: "%02X", $0) }.joined()
        var groups: [String] = []
        var idx = hex.startIndex
        while idx < hex.endIndex {
            let next = hex.index(idx, offsetBy: 8, limitedBy: hex.endIndex) ?? hex.endIndex
            groups.append(String(hex[idx..<next]))
            idx = next
        }
        return "AMVK-" + groups.joined(separator: "-")
    }

    public static func parseRecoveryKey(_ raw: String) -> Data? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if cleaned.hasPrefix("AMVK-") {
            cleaned.removeFirst(5)
        } else if cleaned.hasPrefix("AMVK") {
            cleaned.removeFirst(4)
        }
        cleaned = cleaned.replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard cleaned.count == 64 else { return nil }
        var data = Data(capacity: 32)
        var idx = cleaned.startIndex
        while idx < cleaned.endIndex {
            let next = cleaned.index(idx, offsetBy: 2)
            guard let byte = UInt8(cleaned[idx..<next], radix: 16) else { return nil }
            data.append(byte)
            idx = next
        }
        return data.count == 32 ? data : nil
    }

    public static func deriveKey(
        passphrase: String,
        salt: Data,
        iterations: Int = defaultPBKDF2Iterations
    ) throws -> Data {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, iterations >= 10_000, !salt.isEmpty else {
            throw VaultSyncError.invalidRecoveryKeyOrPassphrase
        }
        let passData = Data(trimmed.utf8)
        var derived = Data(repeating: 0, count: 32)
        let status: Int32 = derived.withUnsafeMutableBytes { derivedPtr in
            salt.withUnsafeBytes { saltPtr in
                passData.withUnsafeBytes { passPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passData.count,
                        saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        UInt32(iterations),
                        derivedPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        32
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VaultSyncError.keyDerivationFailed
        }
        return derived
    }

    public static func seal(
        payload: SyncVaultPayload,
        keyData: Data,
        kdf: VaultKDFKind = .keychainRaw,
        salt: Data? = nil,
        iterations: Int = 0
    ) throws -> EncryptedVaultEnvelope {
        guard keyData.count == 32 else { throw VaultSyncError.missingMasterKey }
        let plaintext = try CoreJSON.makeEncoder().encode(payload)
        let nonce = AES.GCM.Nonce()
        let sealed = try AES.GCM.seal(
            plaintext,
            using: SymmetricKey(data: keyData),
            nonce: nonce,
            authenticating: aad
        )
        return EncryptedVaultEnvelope(
            magic: EncryptedVaultEnvelope.expectedMagic,
            kdf: kdf,
            iterations: iterations,
            saltBase64: salt?.base64EncodedString(),
            nonceBase64: Data(nonce).base64EncodedString(),
            ciphertextBase64: sealed.ciphertext.base64EncodedString(),
            tagBase64: sealed.tag.base64EncodedString(),
            updatedAt: payload.exportedAt,
            deviceName: payload.deviceName,
            accountCount: payload.accounts.count,
            ruleCount: payload.rules.count,
            snoozeCount: payload.snoozes.count
        )
    }

    public static func open(
        envelope: EncryptedVaultEnvelope,
        keyData: Data
    ) throws -> SyncVaultPayload {
        guard envelope.magic == EncryptedVaultEnvelope.expectedMagic else {
            throw VaultSyncError.invalidEnvelopeFormat
        }
        guard keyData.count == 32 else {
            throw VaultSyncError.missingMasterKey
        }
        guard let nonceData = Data(base64Encoded: envelope.nonceBase64),
              let ciphertext = Data(base64Encoded: envelope.ciphertextBase64),
              let tag = Data(base64Encoded: envelope.tagBase64),
              let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag) else {
            throw VaultSyncError.invalidEnvelopeFormat
        }
        let plaintext: Data
        do {
            plaintext = try AES.GCM.open(box, using: SymmetricKey(data: keyData), authenticating: aad)
        } catch {
            throw VaultSyncError.decryptionFailed
        }
        do {
            return try CoreJSON.makeDecoder().decode(SyncVaultPayload.self, from: plaintext)
        } catch {
            throw VaultSyncError.invalidEnvelopeFormat
        }
    }
}

// MARK: - Vault Keychain Persistence (Survives App Uninstall & Reinstall)

public protocol VaultKeyStoreProtocol: Sendable {
    func saveMasterKey(_ keyData: Data) throws
    func loadMasterKey() throws -> Data?
    func deleteMasterKey() throws
}

public final class KeychainVaultKeyStore: VaultKeyStoreProtocol {
    private let service: String
    private let account: String

    public init(service: String = "com.aethermail.vault-sync", account: String = "master-key-v1") {
        self.service = service
        self.account = account
    }

    private func baseQuery() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
    }

    public func saveMasterKey(_ keyData: Data) throws {
        let query = baseQuery()
        let attrs: [String: Any] = [kSecValueData as String: keyData]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecSuccess { return }
        if status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
        var addQuery = query
        addQuery[kSecValueData as String] = keyData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retry = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
            guard retry == errSecSuccess else { throw KeychainError.unexpectedStatus(retry) }
            return
        }
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    public func loadMasterKey() throws -> Data? {
        var query = baseQuery()
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError.unexpectedStatus(status) }
        return item as? Data
    }

    public func deleteMasterKey() throws {
        let status = SecItemDelete(baseQuery() as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}

public final class InMemoryVaultKeyStore: VaultKeyStoreProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var keyData: Data?

    public init(initialKey: Data? = nil) {
        self.keyData = initialKey
    }

    public func saveMasterKey(_ keyData: Data) throws {
        lock.lock()
        self.keyData = keyData
        lock.unlock()
    }

    public func loadMasterKey() throws -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return keyData
    }

    public func deleteMasterKey() throws {
        lock.lock()
        self.keyData = nil
        lock.unlock()
    }
}

// MARK: - iCloud Config Sync Service

@MainActor
@Observable
public final class ICloudConfigSyncService {
    private static let enabledKey = "AetherMail.ICloudSyncEnabled"
    private static let autoRestoreKey = "AetherMail.ICloudAutoRestore"
    private static let usesPassphraseKey = "AetherMail.ICloudUsesPassphrase"
    private static let saltBase64Key = "AetherMail.ICloudPassphraseSalt"
    private static let lastSyncedAtKey = "AetherMail.ICloudLastSyncedAt"

    public let vaultFileURL: URL?
    public let isICloudDriveAvailable: Bool
    private let keyStore: any VaultKeyStoreProtocol
    private let defaults: UserDefaults

    public var isEnabled: Bool {
        didSet { defaults.set(isEnabled, forKey: Self.enabledKey) }
    }
    public var autoRestoreOnEmptyLaunch: Bool {
        didSet { defaults.set(autoRestoreOnEmptyLaunch, forKey: Self.autoRestoreKey) }
    }
    public var usesCustomPassphrase: Bool {
        didSet { defaults.set(usesCustomPassphrase, forKey: Self.usesPassphraseKey) }
    }
    public var remoteVaultSummary: VaultSummary?
    public var lastSyncedAt: Date?
    public var isSyncing: Bool = false
    public var canAutoDecrypt: Bool = false
    public var needsUnlockToRestore: Bool = false
    public var statusMessage: String?
    public var lastErrorMessage: String?

    public static func defaultICloudDocsRoot() -> URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    public static func defaultICloudVaultURL() -> URL? {
        let root = defaultICloudDocsRoot()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        return root
            .appendingPathComponent("AetherMail", isDirectory: true)
            .appendingPathComponent("sync-vault.aethervault")
    }

    public init(
        vaultFileURL: URL? = ICloudConfigSyncService.defaultICloudVaultURL(),
        keyStore: any VaultKeyStoreProtocol = KeychainVaultKeyStore(),
        defaults: UserDefaults = .standard
    ) {
        self.vaultFileURL = vaultFileURL
        self.isICloudDriveAvailable = vaultFileURL != nil
        self.keyStore = keyStore
        self.defaults = defaults

        if defaults.object(forKey: Self.enabledKey) != nil {
            self.isEnabled = defaults.bool(forKey: Self.enabledKey)
        } else {
            self.isEnabled = vaultFileURL != nil
        }

        if defaults.object(forKey: Self.autoRestoreKey) != nil {
            self.autoRestoreOnEmptyLaunch = defaults.bool(forKey: Self.autoRestoreKey)
        } else {
            self.autoRestoreOnEmptyLaunch = true
        }

        self.usesCustomPassphrase = defaults.bool(forKey: Self.usesPassphraseKey)
        if let ts = defaults.object(forKey: Self.lastSyncedAtKey) as? Double, ts > 0 {
            self.lastSyncedAt = Date(timeIntervalSince1970: ts)
        }
        refreshRemoteStatus()
    }

    public func refreshRemoteStatus() {
        guard let url = vaultFileURL,
              let envelope = try? readEnvelope(from: url) else {
            remoteVaultSummary = nil
            canAutoDecrypt = false
            needsUnlockToRestore = false
            return
        }
        remoteVaultSummary = envelope.summary
        if let keyData = try? keyStore.loadMasterKey(),
           (try? VaultCrypto.open(envelope: envelope, keyData: keyData)) != nil {
            canAutoDecrypt = true
            needsUnlockToRestore = false
        } else {
            canAutoDecrypt = false
        }
    }

    public func ensureMasterKey() throws -> Data {
        if let existing = try keyStore.loadMasterKey(), existing.count == 32 {
            return existing
        }
        let generated = VaultCrypto.generateMasterKey()
        try keyStore.saveMasterKey(generated)
        return generated
    }

    public func currentRecoveryKeyString() -> String? {
        guard let key = try? ensureMasterKey() else { return nil }
        return VaultCrypto.formatRecoveryKey(key)
    }

    public func configureCustomPassphrase(_ passphrase: String, payload: SyncVaultPayload) throws {
        let salt = VaultCrypto.generateSalt()
        let derivedKey = try VaultCrypto.deriveKey(
            passphrase: passphrase,
            salt: salt,
            iterations: VaultCrypto.defaultPBKDF2Iterations
        )
        try keyStore.saveMasterKey(derivedKey)
        defaults.set(salt.base64EncodedString(), forKey: Self.saltBase64Key)
        usesCustomPassphrase = true
        try backupNow(payload: payload)
        statusMessage = "已启用自定义口令加密（PBKDF2-SHA256 + AES-256-GCM）并缓存至本机钥匙串"
    }

    public func switchToAutomaticKeychainKey(payload: SyncVaultPayload) throws {
        let key = VaultCrypto.generateMasterKey()
        try keyStore.saveMasterKey(key)
        defaults.removeObject(forKey: Self.saltBase64Key)
        usesCustomPassphrase = false
        try backupNow(payload: payload)
        statusMessage = "已切换为自动钥匙串主密钥加密"
    }

    public func backupNow(payload: SyncVaultPayload) throws {
        guard let url = vaultFileURL else {
            lastErrorMessage = VaultSyncError.iCloudDriveUnavailable.localizedDescription
            throw VaultSyncError.iCloudDriveUnavailable
        }
        isSyncing = true
        defer { isSyncing = false }

        do {
            let envelope = try sealCurrentPayload(payload)
            try writeEnvelope(envelope, to: url)
            lastSyncedAt = envelope.updatedAt
            defaults.set(envelope.updatedAt.timeIntervalSince1970, forKey: Self.lastSyncedAtKey)
            remoteVaultSummary = envelope.summary
            canAutoDecrypt = true
            needsUnlockToRestore = false
            lastErrorMessage = nil
            statusMessage = "已加密同步 \(payload.accounts.count) 个账号与 \(payload.rules.count) 条规则至 iCloud"
            AppLogger.record(category: "sync", "iCloud vault encrypted & synced: accounts=\(payload.accounts.count) rules=\(payload.rules.count)")
        } catch {
            lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    public func restorePayload(passphraseOrRecoveryKey: String? = nil) throws -> SyncVaultPayload {
        guard let url = vaultFileURL else {
            throw VaultSyncError.iCloudDriveUnavailable
        }
        return try importEncryptedBackup(from: url, passphraseOrRecoveryKey: passphraseOrRecoveryKey)
    }

    public func exportEncryptedBackup(payload: SyncVaultPayload, to destinationURL: URL) throws {
        let envelope = try sealCurrentPayload(payload)
        try writeEnvelope(envelope, to: destinationURL)
    }

    public func importEncryptedBackup(
        from sourceURL: URL,
        passphraseOrRecoveryKey: String? = nil
    ) throws -> SyncVaultPayload {
        guard FileManager.default.fileExists(atPath: sourceURL.path) else {
            throw VaultSyncError.vaultNotFound
        }
        let envelope = try readEnvelope(from: sourceURL)

        let resolvedKey: Data
        if let rawInput = passphraseOrRecoveryKey?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawInput.isEmpty {
            if let parsed = VaultCrypto.parseRecoveryKey(rawInput) {
                resolvedKey = parsed
            } else if envelope.kdf == .pbkdf2Sha256,
                      let saltStr = envelope.saltBase64,
                      let salt = Data(base64Encoded: saltStr) {
                resolvedKey = try VaultCrypto.deriveKey(
                    passphrase: rawInput,
                    salt: salt,
                    iterations: max(10_000, envelope.iterations)
                )
            } else {
                throw VaultSyncError.invalidRecoveryKeyOrPassphrase
            }
            let payload = try VaultCrypto.open(envelope: envelope, keyData: resolvedKey)
            // Cache decrypted key in Login Keychain so future launches/reinstalls auto-decrypt seamlessly!
            try? keyStore.saveMasterKey(resolvedKey)
            if envelope.kdf == .pbkdf2Sha256, let saltStr = envelope.saltBase64 {
                defaults.set(saltStr, forKey: Self.saltBase64Key)
                usesCustomPassphrase = true
            } else {
                usesCustomPassphrase = false
            }
            canAutoDecrypt = true
            needsUnlockToRestore = false
            lastErrorMessage = nil
            return payload
        } else {
            guard let cachedKey = try keyStore.loadMasterKey(), cachedKey.count == 32 else {
                needsUnlockToRestore = true
                throw VaultSyncError.missingMasterKey
            }
            let payload = try VaultCrypto.open(envelope: envelope, keyData: cachedKey)
            canAutoDecrypt = true
            needsUnlockToRestore = false
            lastErrorMessage = nil
            return payload
        }
    }

    private func sealCurrentPayload(_ payload: SyncVaultPayload) throws -> EncryptedVaultEnvelope {
        let keyData = try ensureMasterKey()
        if usesCustomPassphrase,
           let saltStr = defaults.string(forKey: Self.saltBase64Key),
           let salt = Data(base64Encoded: saltStr) {
            return try VaultCrypto.seal(
                payload: payload,
                keyData: keyData,
                kdf: .pbkdf2Sha256,
                salt: salt,
                iterations: VaultCrypto.defaultPBKDF2Iterations
            )
        }
        return try VaultCrypto.seal(
            payload: payload,
            keyData: keyData,
            kdf: .keychainRaw,
            salt: nil,
            iterations: 0
        )
    }

    private func writeEnvelope(_ envelope: EncryptedVaultEnvelope, to url: URL) throws {
        let encoder = CoreJSON.makeEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(envelope)
        let dir = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var coordinatorError: NSError?
            var writeError: Error?
            let coordinator = NSFileCoordinator(filePresenter: nil)
            coordinator.coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { targetURL in
                do {
                    try data.write(to: targetURL, options: .atomic)
                } catch {
                    writeError = error
                }
            }
            if let err = writeError ?? coordinatorError {
                throw VaultSyncError.ioFailed(err.localizedDescription)
            }
        } catch let e as VaultSyncError {
            throw e
        } catch {
            throw VaultSyncError.ioFailed(error.localizedDescription)
        }
    }

    private func readEnvelope(from url: URL) throws -> EncryptedVaultEnvelope {
        var coordinatorError: NSError?
        var readData: Data?
        var readError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinatorError) { targetURL in
            do {
                readData = try Data(contentsOf: targetURL)
            } catch {
                readError = error
            }
        }
        guard let data = readData else {
            throw VaultSyncError.ioFailed((readError ?? coordinatorError)?.localizedDescription ?? "无法读取文件")
        }
        do {
            return try CoreJSON.makeDecoder().decode(EncryptedVaultEnvelope.self, from: data)
        } catch {
            throw VaultSyncError.invalidEnvelopeFormat
        }
    }
}
