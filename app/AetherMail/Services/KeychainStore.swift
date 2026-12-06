import Foundation
import Security

public struct OAuthTokens: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String?
    public var expiresAt: Date?
    public var scope: String?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil, scope: String? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scope = scope
    }
}

public enum KeychainError: Error, LocalizedError, Equatable, Sendable {
    case unexpectedStatus(OSStatus)
    case encodingFailed
    case decodingFailed
    case unimplemented

    public var errorDescription: String? {
        switch self {
        case let .unexpectedStatus(status):
            return "macOS 钥匙串访问失败（状态码 \(status)），请检查钥匙串权限后重试"
        case .encodingFailed:
            return "凭据编码失败"
        case .decodingFailed:
            return "钥匙串中的凭据已损坏或格式无效，请重新登录"
        case .unimplemented:
            return "当前环境不支持钥匙串操作"
        }
    }
}

public protocol KeychainStoreProtocol: Sendable {
    func saveOAuthTokens(_ tokens: OAuthTokens, accountId: String) throws
    func loadOAuthTokens(accountId: String) throws -> OAuthTokens?
    func savePassword(_ password: String, accountId: String) throws
    func loadPassword(accountId: String) throws -> String?
    func deleteCredential(accountId: String) throws
}

public final class KeychainStore: KeychainStoreProtocol {
    public let service: String

    public init(service: String = "com.aethermail.credentials") {
        self.service = service
    }

    public func saveOAuthTokens(_ tokens: OAuthTokens, accountId: String) throws {
        let data: Data
        do {
            data = try CoreJSON.makeEncoder().encode(tokens)
        } catch {
            throw KeychainError.encodingFailed
        }
        try upsertData(data, key: oauthKey(for: accountId))
    }

    public func loadOAuthTokens(accountId: String) throws -> OAuthTokens? {
        guard let data = try loadData(key: oauthKey(for: accountId)) else {
            return nil
        }
        do {
            return try CoreJSON.makeDecoder().decode(OAuthTokens.self, from: data)
        } catch {
            throw KeychainError.decodingFailed
        }
    }

    public func savePassword(_ password: String, accountId: String) throws {
        guard let data = password.data(using: .utf8) else {
            throw KeychainError.encodingFailed
        }
        try upsertData(data, key: passwordKey(for: accountId))
    }

    public func loadPassword(accountId: String) throws -> String? {
        guard let data = try loadData(key: passwordKey(for: accountId)) else {
            return nil
        }
        guard let password = String(data: data, encoding: .utf8) else {
            throw KeychainError.decodingFailed
        }
        return password
    }

    public func deleteCredential(accountId: String) throws {
        try deleteKey(oauthKey(for: accountId))
        try deleteKey(passwordKey(for: accountId))
    }

    private func oauthKey(for accountId: String) -> String { "oauth.\(accountId)" }
    private func passwordKey(for accountId: String) -> String { "password.\(accountId)" }

    private func baseQuery(key: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key
        ]
    }

    private func upsertData(_ data: Data, key: String) throws {
        let query = baseQuery(key: key)
        let updateAttributes: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)

        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(updateStatus)
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        if addStatus == errSecDuplicateItem {
            let retryStatus = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
            guard retryStatus == errSecSuccess else {
                throw KeychainError.unexpectedStatus(retryStatus)
            }
            return
        }
        guard addStatus == errSecSuccess else {
            throw KeychainError.unexpectedStatus(addStatus)
        }
    }

    private func loadData(key: String) throws -> Data? {
        var query = baseQuery(key: key)
        query[kSecReturnData as String] = kCFBooleanTrue
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainError.unexpectedStatus(status)
        }
        return item as? Data
    }

    private func deleteKey(_ key: String) throws {
        let status = SecItemDelete(baseQuery(key: key) as CFDictionary)
        if status != errSecSuccess && status != errSecItemNotFound {
            throw KeychainError.unexpectedStatus(status)
        }
    }
}
