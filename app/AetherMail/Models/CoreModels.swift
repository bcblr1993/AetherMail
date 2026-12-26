import Foundation

// MARK: - JSON Coding Helpers

public enum CoreJSON {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            try container.encode(formatter.string(from: date))
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let raw = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: raw) {
                return date
            }
            let standard = ISO8601DateFormatter()
            standard.formatOptions = [.withInternetDateTime]
            if let date = standard.date(from: raw) {
                return date
            }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO8601 date string: \(raw)"
            )
        }
        return decoder
    }
}

public struct EmptyResult: Codable, Equatable, Sendable {}

// MARK: - Config & Errors

public struct CoreConfig: Codable, Equatable, Sendable {
    public var dataDir: String
    public var logLevel: String?
    public var enableSearch: Bool

    enum CodingKeys: String, CodingKey {
        case dataDir = "data_dir"
        case logLevel = "log_level"
        case enableSearch = "enable_search"
    }

    public init(dataDir: String, logLevel: String? = "info", enableSearch: Bool = true) {
        self.dataDir = dataDir
        self.logLevel = logLevel
        self.enableSearch = enableSearch
    }
}

public enum ErrorCode: String, Codable, Equatable, Sendable {
    case invalidRequest = "invalid_request"
    case notFound = "not_found"
    case storageError = "storage_error"
    case searchError = "search_error"
    case autoError = "auto_error"
    case syncError = "sync_error"
    case authError = "auth_error"
    case validationError = "validation_error"
    case internalError = "internal_error"
    case notImplemented = "not_implemented"
}

public struct RpcError: Codable, Equatable, Sendable, LocalizedError {
    public let code: ErrorCode
    public let message: String
    public let retryable: Bool

    public var errorDescription: String? { message }

    public init(code: ErrorCode, message: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public struct RpcResponse<T: Codable & Sendable>: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let result: T?
    public let error: RpcError?

    public init(id: String, ok: Bool, result: T?, error: RpcError?) {
        self.id = id
        self.ok = ok
        self.result = result
        self.error = error
    }
}

public struct PingResult: Codable, Equatable, Sendable {
    public let version: String
    public let protocolVersion: UInt32
    public let timestamp: Date

    enum CodingKeys: String, CodingKey {
        case version
        case protocolVersion = "protocol_version"
        case timestamp
    }
}

// MARK: - Accounts & Credentials

public enum ProviderKind: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case gmail
    case outlook
    case qq
    case netease163
    case icloud
    case customImap = "custom_imap"

    public var displayName: String {
        switch self {
        case .gmail: return "Gmail"
        case .outlook: return "Outlook"
        case .qq: return "QQ 邮箱"
        case .netease163: return "网易 163"
        case .icloud: return "iCloud 邮箱"
        case .customImap: return "企业邮 / IMAP"
        }
    }
}

public enum AuthKind: String, Codable, Equatable, Hashable, Sendable {
    case oauth2Pkce = "o_auth2_pkce"
    case appPassword = "app_password"
    case password
}

public enum TlsMode: String, Codable, Equatable, Hashable, Sendable {
    case implicitTls = "implicit_tls"
    case startTls = "start_tls"
    case plaintext
}

public struct ServerEndpoint: Codable, Equatable, Hashable, Sendable {
    public var host: String
    public var port: UInt16
    public var tls: TlsMode

    public init(host: String, port: UInt16, tls: TlsMode) {
        self.host = host
        self.port = port
        self.tls = tls
    }
}

public struct AccountConfig: Codable, Equatable, Identifiable, Hashable, Sendable {
    public var id: String
    public var email: String
    public var displayName: String?
    public var provider: ProviderKind
    public var authKind: AuthKind
    public var imap: ServerEndpoint?
    public var smtp: ServerEndpoint?
    public var oauthClientId: String?
    public var apiBaseUrl: String?
    public var syncEnabled: Bool
    public var createdAt: Date
    public var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, email, provider, imap, smtp
        case displayName = "display_name"
        case authKind = "auth_kind"
        case oauthClientId = "oauth_client_id"
        case apiBaseUrl = "api_base_url"
        case syncEnabled = "sync_enabled"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        email: String,
        displayName: String? = nil,
        provider: ProviderKind,
        authKind: AuthKind,
        imap: ServerEndpoint? = nil,
        smtp: ServerEndpoint? = nil,
        oauthClientId: String? = nil,
        apiBaseUrl: String? = nil,
        syncEnabled: Bool = true,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.email = email
        self.displayName = displayName
        self.provider = provider
        self.authKind = authKind
        self.imap = imap
        self.smtp = smtp
        self.oauthClientId = oauthClientId
        self.apiBaseUrl = apiBaseUrl
        self.syncEnabled = syncEnabled
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum CredentialPayload: Codable, Equatable, Sendable {
    case oauth2(accessToken: String, refreshToken: String?, expiresAt: Date?, scope: String?)
    case password(username: String, secret: String)

    private enum CodingKeys: String, CodingKey {
        case kind, data
    }

    private enum OAuth2Keys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case scope
    }

    private enum PasswordKeys: String, CodingKey {
        case username, secret
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .oauth2(accessToken, refreshToken, expiresAt, scope):
            try container.encode("o_auth2", forKey: .kind)
            var data = container.nestedContainer(keyedBy: OAuth2Keys.self, forKey: .data)
            try data.encode(accessToken, forKey: .accessToken)
            try data.encodeIfPresent(refreshToken, forKey: .refreshToken)
            try data.encodeIfPresent(expiresAt, forKey: .expiresAt)
            try data.encodeIfPresent(scope, forKey: .scope)
        case let .password(username, secret):
            try container.encode("password", forKey: .kind)
            var data = container.nestedContainer(keyedBy: PasswordKeys.self, forKey: .data)
            try data.encode(username, forKey: .username)
            try data.encode(secret, forKey: .secret)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "o_auth2":
            let data = try container.nestedContainer(keyedBy: OAuth2Keys.self, forKey: .data)
            self = .oauth2(
                accessToken: try data.decode(String.self, forKey: .accessToken),
                refreshToken: try data.decodeIfPresent(String.self, forKey: .refreshToken),
                expiresAt: try data.decodeIfPresent(Date.self, forKey: .expiresAt),
                scope: try data.decodeIfPresent(String.self, forKey: .scope)
            )
        case "password":
            let data = try container.nestedContainer(keyedBy: PasswordKeys.self, forKey: .data)
            self = .password(
                username: try data.decode(String.self, forKey: .username),
                secret: try data.decode(String.self, forKey: .secret)
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown credential kind: \(kind)")
        }
    }
}

public struct OAuth2BeginResult: Codable, Equatable, Sendable {
    public let authorizationUrl: String
    public let state: String
    public let codeVerifier: String

    enum CodingKeys: String, CodingKey {
        case authorizationUrl = "authorization_url"
        case state
        case codeVerifier = "code_verifier"
    }
}

public struct OAuth2TokenResult: Codable, Equatable, Sendable {
    public let accessToken: String
    public let refreshToken: String?
    public let expiresAt: Date?
    public let scope: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case scope
    }
}

// MARK: - Folders, Messages & Mutations

public enum FolderRole: String, Codable, Equatable, Hashable, Sendable {
    case inbox
    case sent
    case drafts
    case trash
    case spam
    case archive
    case starred
    case allMail = "all_mail"
    case custom
}

public struct Folder: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let accountId: String
    public let remoteId: String
    public let name: String
    public let role: FolderRole
    public let unreadCount: UInt32
    public let totalCount: UInt32
    public let uidValidity: UInt32?
    public let syncCursor: String?

    enum CodingKeys: String, CodingKey {
        case id, name, role
        case accountId = "account_id"
        case remoteId = "remote_id"
        case unreadCount = "unread_count"
        case totalCount = "total_count"
        case uidValidity = "uid_validity"
        case syncCursor = "sync_cursor"
    }
}

public struct EmailAddress: Codable, Equatable, Hashable, Sendable {
    public var name: String?
    public var address: String

    public init(name: String? = nil, address: String) {
        self.name = name
        self.address = address
    }
}

public struct AttachmentMeta: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let messageId: String
    public let filename: String
    public let contentType: String
    public let sizeBytes: UInt64
    public let contentId: String?
    public let isInline: Bool
    public let blake3Hash: String

    enum CodingKeys: String, CodingKey {
        case id, filename
        case messageId = "message_id"
        case contentType = "content_type"
        case sizeBytes = "size_bytes"
        case contentId = "content_id"
        case isInline = "is_inline"
        case blake3Hash = "blake3_hash"
    }

    public init(
        id: String,
        messageId: String,
        filename: String,
        contentType: String,
        sizeBytes: UInt64,
        contentId: String? = nil,
        isInline: Bool = false,
        blake3Hash: String
    ) {
        self.id = id
        self.messageId = messageId
        self.filename = filename
        self.contentType = contentType
        self.sizeBytes = sizeBytes
        self.contentId = contentId
        self.isInline = isInline
        self.blake3Hash = blake3Hash
    }
}

public struct AttachmentBytesResult: Codable, Equatable, Sendable {
    public let attachmentId: String
    public let filename: String
    public let contentType: String
    public let dataBase64: String

    enum CodingKeys: String, CodingKey {
        case attachmentId = "attachment_id"
        case filename
        case contentType = "content_type"
        case dataBase64 = "data_base64"
    }
}

public enum MessageCategory: String, Codable, Equatable, Hashable, Sendable {
    case normal
    case otp
    case bill
    case logistics
    case newsletter
    case notification
}

public struct MessageSummary: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var accountId: String
    public var folderId: String
    public var threadId: String?
    public var remoteId: String
    public var uid: UInt32?
    public var messageIdHeader: String?
    public var subject: String
    public var from: EmailAddress
    public var to: [EmailAddress]
    public var snippet: String
    public var receivedAt: Date
    public var sentAt: Date?
    public var isRead: Bool
    public var isStarred: Bool
    public var hasAttachments: Bool
    public var category: MessageCategory
    public var labels: [String]
    public var trackingPixelsStripped: UInt32

    enum CodingKeys: String, CodingKey {
        case id, uid, subject, from, to, snippet, category, labels
        case accountId = "account_id"
        case folderId = "folder_id"
        case threadId = "thread_id"
        case remoteId = "remote_id"
        case messageIdHeader = "message_id_header"
        case receivedAt = "received_at"
        case sentAt = "sent_at"
        case isRead = "is_read"
        case isStarred = "is_starred"
        case hasAttachments = "has_attachments"
        case trackingPixelsStripped = "tracking_pixels_stripped"
    }

    public init(
        id: String,
        accountId: String,
        folderId: String,
        threadId: String? = nil,
        remoteId: String = "",
        uid: UInt32? = nil,
        messageIdHeader: String? = nil,
        subject: String,
        from: EmailAddress,
        to: [EmailAddress] = [],
        snippet: String,
        receivedAt: Date = Date(),
        sentAt: Date? = nil,
        isRead: Bool = false,
        isStarred: Bool = false,
        hasAttachments: Bool = false,
        category: MessageCategory = .normal,
        labels: [String] = [],
        trackingPixelsStripped: UInt32 = 0
    ) {
        self.id = id
        self.accountId = accountId
        self.folderId = folderId
        self.threadId = threadId
        self.remoteId = remoteId
        self.uid = uid
        self.messageIdHeader = messageIdHeader
        self.subject = subject
        self.from = from
        self.to = to
        self.snippet = snippet
        self.receivedAt = receivedAt
        self.sentAt = sentAt
        self.isRead = isRead
        self.isStarred = isStarred
        self.hasAttachments = hasAttachments
        self.category = category
        self.labels = labels
        self.trackingPixelsStripped = trackingPixelsStripped
    }
}

public struct HeaderPair: Codable, Equatable, Sendable {
    public let name: String
    public let value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

public struct MessageDetail: Codable, Equatable, Sendable {
    public var summary: MessageSummary
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var replyTo: [EmailAddress]
    public var textBody: String?
    public var htmlBody: String?
    public var sanitizedHtmlBody: String?
    public var rawBlake3Hash: String
    public var attachments: [AttachmentMeta]
    public var extraction: ExtractionResult?
    public var headers: [HeaderPair]

    enum CodingKeys: String, CodingKey {
        case summary, cc, bcc, attachments, extraction, headers
        case replyTo = "reply_to"
        case textBody = "text_body"
        case htmlBody = "html_body"
        case sanitizedHtmlBody = "sanitized_html_body"
        case rawBlake3Hash = "raw_blake3_hash"
    }

    public init(
        summary: MessageSummary,
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        replyTo: [EmailAddress] = [],
        textBody: String? = nil,
        htmlBody: String? = nil,
        sanitizedHtmlBody: String? = nil,
        rawBlake3Hash: String = "",
        attachments: [AttachmentMeta] = [],
        extraction: ExtractionResult? = nil,
        headers: [HeaderPair] = []
    ) {
        self.summary = summary
        self.cc = cc
        self.bcc = bcc
        self.replyTo = replyTo
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.sanitizedHtmlBody = sanitizedHtmlBody
        self.rawBlake3Hash = rawBlake3Hash
        self.attachments = attachments
        self.extraction = extraction
        self.headers = headers
    }
}

public struct ComposeAttachment: Codable, Equatable, Sendable {
    public var filename: String
    public var contentType: String
    public var dataBase64: String

    enum CodingKeys: String, CodingKey {
        case filename
        case contentType = "content_type"
        case dataBase64 = "data_base64"
    }

    public init(filename: String, contentType: String, dataBase64: String) {
        self.filename = filename
        self.contentType = contentType
        self.dataBase64 = dataBase64
    }
}

public struct ComposeMessage: Codable, Equatable, Sendable {
    public var accountId: String
    public var to: [EmailAddress]
    public var cc: [EmailAddress]
    public var bcc: [EmailAddress]
    public var subject: String
    public var textBody: String?
    public var htmlBody: String?
    public var inReplyTo: String?
    public var references: [String]
    public var attachments: [ComposeAttachment]

    enum CodingKeys: String, CodingKey {
        case to, cc, bcc, subject, references, attachments
        case accountId = "account_id"
        case textBody = "text_body"
        case htmlBody = "html_body"
        case inReplyTo = "in_reply_to"
    }

    public init(
        accountId: String,
        to: [EmailAddress],
        cc: [EmailAddress] = [],
        bcc: [EmailAddress] = [],
        subject: String,
        textBody: String? = nil,
        htmlBody: String? = nil,
        inReplyTo: String? = nil,
        references: [String] = [],
        attachments: [ComposeAttachment] = []
    ) {
        self.accountId = accountId
        self.to = to
        self.cc = cc
        self.bcc = bcc
        self.subject = subject
        self.textBody = textBody
        self.htmlBody = htmlBody
        self.inReplyTo = inReplyTo
        self.references = references
        self.attachments = attachments
    }
}

public struct PageCursor: Codable, Equatable, Sendable {
    public var receivedAtMs: Int64
    public var messageId: String

    enum CodingKeys: String, CodingKey {
        case receivedAtMs = "received_at_ms"
        case messageId = "message_id"
    }

    public init(receivedAtMs: Int64, messageId: String) {
        self.receivedAtMs = receivedAtMs
        self.messageId = messageId
    }
}

public struct ListMessagesQuery: Codable, Equatable, Sendable {
    public var accountId: String?
    public var folderId: String?
    public var folderRole: FolderRole?
    public var category: MessageCategory?
    public var unreadOnly: Bool?
    public var starredOnly: Bool?
    public var cursor: PageCursor?
    public var limit: UInt32

    enum CodingKeys: String, CodingKey {
        case category, cursor, limit
        case accountId = "account_id"
        case folderId = "folder_id"
        case folderRole = "folder_role"
        case unreadOnly = "unread_only"
        case starredOnly = "starred_only"
    }

    public init(
        accountId: String? = nil,
        folderId: String? = nil,
        folderRole: FolderRole? = nil,
        category: MessageCategory? = nil,
        unreadOnly: Bool? = nil,
        starredOnly: Bool? = nil,
        cursor: PageCursor? = nil,
        limit: UInt32 = 100
    ) {
        self.accountId = accountId
        self.folderId = folderId
        self.folderRole = folderRole
        self.category = category
        self.unreadOnly = unreadOnly
        self.starredOnly = starredOnly
        self.cursor = cursor
        self.limit = limit
    }
}

public struct MessagePage: Codable, Equatable, Sendable {
    public var items: [MessageSummary]
    public var nextCursor: PageCursor?
    public var totalEstimate: UInt64?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
        case totalEstimate = "total_estimate"
    }

    public init(items: [MessageSummary], nextCursor: PageCursor? = nil, totalEstimate: UInt64? = nil) {
        self.items = items
        self.nextCursor = nextCursor
        self.totalEstimate = totalEstimate
    }
}

public enum MessageMutation: Codable, Equatable, Sendable {
    case markRead(Bool)
    case markStarred(Bool)
    case moveToFolder(folderId: String)
    case addLabel(String)
    case removeLabel(String)
    case delete(permanent: Bool)

    private enum CodingKeys: String, CodingKey {
        case action, params
    }

    private enum MoveKeys: String, CodingKey {
        case folderId = "folder_id"
    }

    private enum DeleteKeys: String, CodingKey {
        case permanent
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .markRead(value):
            try container.encode("mark_read", forKey: .action)
            try container.encode(value, forKey: .params)
        case let .markStarred(value):
            try container.encode("mark_starred", forKey: .action)
            try container.encode(value, forKey: .params)
        case let .moveToFolder(folderId):
            try container.encode("move_to_folder", forKey: .action)
            var params = container.nestedContainer(keyedBy: MoveKeys.self, forKey: .params)
            try params.encode(folderId, forKey: .folderId)
        case let .addLabel(label):
            try container.encode("add_label", forKey: .action)
            try container.encode(label, forKey: .params)
        case let .removeLabel(label):
            try container.encode("remove_label", forKey: .action)
            try container.encode(label, forKey: .params)
        case let .delete(permanent):
            try container.encode("delete", forKey: .action)
            var params = container.nestedContainer(keyedBy: DeleteKeys.self, forKey: .params)
            try params.encode(permanent, forKey: .permanent)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let action = try container.decode(String.self, forKey: .action)
        switch action {
        case "mark_read":
            self = .markRead(try container.decode(Bool.self, forKey: .params))
        case "mark_starred":
            self = .markStarred(try container.decode(Bool.self, forKey: .params))
        case "move_to_folder":
            let params = try container.nestedContainer(keyedBy: MoveKeys.self, forKey: .params)
            self = .moveToFolder(folderId: try params.decode(String.self, forKey: .folderId))
        case "add_label":
            self = .addLabel(try container.decode(String.self, forKey: .params))
        case "remove_label":
            self = .removeLabel(try container.decode(String.self, forKey: .params))
        case "delete":
            let params = try container.nestedContainer(keyedBy: DeleteKeys.self, forKey: .params)
            self = .delete(permanent: try params.decode(Bool.self, forKey: .permanent))
        default:
            throw DecodingError.dataCorruptedError(forKey: .action, in: container, debugDescription: "Unknown mutation: \(action)")
        }
    }
}

public struct StorageStats: Codable, Equatable, Sendable {
    public let accountCount: UInt64
    public let messageCount: UInt64
    public let uniqueBlobCount: UInt64
    public let logicalBlobBytes: UInt64
    public let physicalBlobBytes: UInt64
    public let sqliteBytes: UInt64
    public let walBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case accountCount = "account_count"
        case messageCount = "message_count"
        case uniqueBlobCount = "unique_blob_count"
        case logicalBlobBytes = "logical_blob_bytes"
        case physicalBlobBytes = "physical_blob_bytes"
        case sqliteBytes = "sqlite_bytes"
        case walBytes = "wal_bytes"
    }
}

public struct FlushMutationsResult: Codable, Equatable, Sendable {
    public let flushed: UInt32
    public let remaining: UInt32

    public init(flushed: UInt32, remaining: UInt32) {
        self.flushed = flushed
        self.remaining = remaining
    }
}

public struct BackfillHistoryResult: Codable, Equatable, Sendable {
    public let fetchedCount: UInt32
    public let oldestUid: UInt32?
    public let nextPageToken: String?
    public let hasMore: Bool
    public let totalRemoteHint: UInt32?

    enum CodingKeys: String, CodingKey {
        case fetchedCount = "fetched_count"
        case oldestUid = "oldest_uid"
        case nextPageToken = "next_page_token"
        case hasMore = "has_more"
        case totalRemoteHint = "total_remote_hint"
    }

    public init(
        fetchedCount: UInt32,
        oldestUid: UInt32? = nil,
        nextPageToken: String? = nil,
        hasMore: Bool = false,
        totalRemoteHint: UInt32? = nil
    ) {
        self.fetchedCount = fetchedCount
        self.oldestUid = oldestUid
        self.nextPageToken = nextPageToken
        self.hasMore = hasMore
        self.totalRemoteHint = totalRemoteHint
    }
}

public struct CompactStorageResult: Codable, Equatable, Sendable {
    public let sqliteBytesBefore: UInt64
    public let sqliteBytesAfter: UInt64
    public let reclaimedBytes: UInt64
    public let prunedBlobs: UInt64
    public let reextractedMessages: UInt64
    public let purgedExtractions: UInt64

    enum CodingKeys: String, CodingKey {
        case sqliteBytesBefore = "sqlite_bytes_before"
        case sqliteBytesAfter = "sqlite_bytes_after"
        case reclaimedBytes = "reclaimed_bytes"
        case prunedBlobs = "pruned_blobs"
        case reextractedMessages = "reextracted_messages"
        case purgedExtractions = "purged_extractions"
    }

    public init(
        sqliteBytesBefore: UInt64 = 0,
        sqliteBytesAfter: UInt64 = 0,
        reclaimedBytes: UInt64 = 0,
        prunedBlobs: UInt64 = 0,
        reextractedMessages: UInt64 = 0,
        purgedExtractions: UInt64 = 0
    ) {
        self.sqliteBytesBefore = sqliteBytesBefore
        self.sqliteBytesAfter = sqliteBytesAfter
        self.reclaimedBytes = reclaimedBytes
        self.prunedBlobs = prunedBlobs
        self.reextractedMessages = reextractedMessages
        self.purgedExtractions = purgedExtractions
    }
}

// MARK: - Extractions

public enum ExtractionKind: String, Codable, Equatable, Hashable, Sendable {
    case otp
    case bill
    case logistics
}

public struct OtpExtraction: Codable, Equatable, Sendable {
    public var code: String
    public var serviceName: String?
    public var expiresInSeconds: UInt32?
    public var expiresAt: Date?
    public var purpose: String?
    public var confidence: Float

    enum CodingKeys: String, CodingKey {
        case code, purpose, confidence
        case serviceName = "service_name"
        case expiresInSeconds = "expires_in_seconds"
        case expiresAt = "expires_at"
    }

    public init(
        code: String,
        serviceName: String? = nil,
        expiresInSeconds: UInt32? = nil,
        expiresAt: Date? = nil,
        purpose: String? = nil,
        confidence: Float = 0.99
    ) {
        self.code = code
        self.serviceName = serviceName
        self.expiresInSeconds = expiresInSeconds
        self.expiresAt = expiresAt
        self.purpose = purpose
        self.confidence = confidence
    }
}

public struct BillExtraction: Codable, Equatable, Sendable {
    public var amount: String
    public var amountMinorUnits: Int64?
    public var currency: String
    public var merchant: String?
    public var dueDate: String?
    public var billingPeriod: String?
    public var invoiceNumber: String?
    public var status: String?
    public var confidence: Float

    enum CodingKeys: String, CodingKey {
        case amount, currency, merchant, status, confidence
        case amountMinorUnits = "amount_minor_units"
        case dueDate = "due_date"
        case billingPeriod = "billing_period"
        case invoiceNumber = "invoice_number"
    }

    public init(
        amount: String,
        amountMinorUnits: Int64? = nil,
        currency: String,
        merchant: String? = nil,
        dueDate: String? = nil,
        billingPeriod: String? = nil,
        invoiceNumber: String? = nil,
        status: String? = nil,
        confidence: Float = 0.95
    ) {
        self.amount = amount
        self.amountMinorUnits = amountMinorUnits
        self.currency = currency
        self.merchant = merchant
        self.dueDate = dueDate
        self.billingPeriod = billingPeriod
        self.invoiceNumber = invoiceNumber
        self.status = status
        self.confidence = confidence
    }
}

public struct LogisticsExtraction: Codable, Equatable, Sendable {
    public var trackingNumber: String
    public var carrier: String?
    public var carrierCode: String?
    public var status: String?
    public var estimatedDelivery: String?
    public var origin: String?
    public var destination: String?
    public var confidence: Float

    enum CodingKeys: String, CodingKey {
        case carrier, status, origin, destination, confidence
        case trackingNumber = "tracking_number"
        case carrierCode = "carrier_code"
        case estimatedDelivery = "estimated_delivery"
    }

    public init(
        trackingNumber: String,
        carrier: String? = nil,
        carrierCode: String? = nil,
        status: String? = nil,
        estimatedDelivery: String? = nil,
        origin: String? = nil,
        destination: String? = nil,
        confidence: Float = 0.95
    ) {
        self.trackingNumber = trackingNumber
        self.carrier = carrier
        self.carrierCode = carrierCode
        self.status = status
        self.estimatedDelivery = estimatedDelivery
        self.origin = origin
        self.destination = destination
        self.confidence = confidence
    }
}

public enum ExtractionData: Codable, Equatable, Sendable {
    case otp(OtpExtraction)
    case bill(BillExtraction)
    case logistics(LogisticsExtraction)

    private enum CodingKeys: String, CodingKey {
        case kind, data
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .otp(payload):
            try container.encode("otp", forKey: .kind)
            try container.encode(payload, forKey: .data)
        case let .bill(payload):
            try container.encode("bill", forKey: .kind)
            try container.encode(payload, forKey: .data)
        case let .logistics(payload):
            try container.encode("logistics", forKey: .kind)
            try container.encode(payload, forKey: .data)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "otp":
            self = .otp(try container.decode(OtpExtraction.self, forKey: .data))
        case "bill":
            self = .bill(try container.decode(BillExtraction.self, forKey: .data))
        case "logistics":
            self = .logistics(try container.decode(LogisticsExtraction.self, forKey: .data))
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: container, debugDescription: "Unknown extraction data kind: \(kind)")
        }
    }
}

public struct ExtractionResult: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var messageId: String
    public var accountId: String
    public var kind: ExtractionKind
    public var data: ExtractionData
    public var extractedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, kind, data
        case messageId = "message_id"
        case accountId = "account_id"
        case extractedAt = "extracted_at"
    }

    public init(
        id: String,
        messageId: String,
        accountId: String,
        kind: ExtractionKind,
        data: ExtractionData,
        extractedAt: Date = Date()
    ) {
        self.id = id
        self.messageId = messageId
        self.accountId = accountId
        self.kind = kind
        self.data = data
        self.extractedAt = extractedAt
    }
}

// MARK: - Automation Rules

public enum LogicalOp: String, Codable, Equatable, Hashable, Sendable {
    case and
    case or
}

public enum RuleField: Codable, Equatable, Hashable, Sendable {
    case fromAddress
    case fromDomain
    case toAddress
    case subject
    case bodyText
    case hasAttachment
    case category
    case header(String)
    case accountId

    private enum CodingKeys: String, CodingKey {
        case field, name
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .fromAddress: try container.encode("from_address", forKey: .field)
        case .fromDomain: try container.encode("from_domain", forKey: .field)
        case .toAddress: try container.encode("to_address", forKey: .field)
        case .subject: try container.encode("subject", forKey: .field)
        case .bodyText: try container.encode("body_text", forKey: .field)
        case .hasAttachment: try container.encode("has_attachment", forKey: .field)
        case .category: try container.encode("category", forKey: .field)
        case let .header(name):
            try container.encode("header", forKey: .field)
            try container.encode(name, forKey: .name)
        case .accountId: try container.encode("account_id", forKey: .field)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let field = try container.decode(String.self, forKey: .field)
        switch field {
        case "from_address": self = .fromAddress
        case "from_domain": self = .fromDomain
        case "to_address": self = .toAddress
        case "subject": self = .subject
        case "body_text": self = .bodyText
        case "has_attachment": self = .hasAttachment
        case "category": self = .category
        case "header": self = .header(try container.decode(String.self, forKey: .name))
        case "account_id": self = .accountId
        default:
            throw DecodingError.dataCorruptedError(forKey: .field, in: container, debugDescription: "Unknown rule field: \(field)")
        }
    }
}

public enum RuleOperator: String, Codable, Equatable, Hashable, Sendable {
    case equals
    case notEquals = "not_equals"
    case contains
    case notContains = "not_contains"
    case startsWith = "starts_with"
    case endsWith = "ends_with"
    case matchesRegex = "matches_regex"
    case isTrue = "is_true"
    case isFalse = "is_false"
}

public struct RulePredicate: Codable, Equatable, Sendable {
    public var field: RuleField
    public var operatorKind: RuleOperator
    public var value: String
    public var caseSensitive: Bool

    enum CodingKeys: String, CodingKey {
        case field, value
        case operatorKind = "operator"
        case caseSensitive = "case_sensitive"
    }

    public init(field: RuleField, operatorKind: RuleOperator, value: String, caseSensitive: Bool = false) {
        self.field = field
        self.operatorKind = operatorKind
        self.value = value
        self.caseSensitive = caseSensitive
    }
}

public struct RuleConditionGroup: Codable, Equatable, Sendable {
    public var op: LogicalOp
    public var predicates: [RulePredicate]
    public var groups: [RuleConditionGroup]

    public init(op: LogicalOp = .and, predicates: [RulePredicate] = [], groups: [RuleConditionGroup] = []) {
        self.op = op
        self.predicates = predicates
        self.groups = groups
    }
}

public enum RuleAction: Codable, Equatable, Sendable {
    case moveToFolder(folderRole: FolderRole?, folderName: String?)
    case markRead
    case star
    case addLabel(label: String)
    case setCategory(category: MessageCategory)
    case skipNotification
    case markSpam

    private enum CodingKeys: String, CodingKey {
        case action, params
    }

    private enum MoveParamsKeys: String, CodingKey {
        case folderRole = "folder_role"
        case folderName = "folder_name"
    }

    private enum LabelParamsKeys: String, CodingKey {
        case label
    }

    private enum CategoryParamsKeys: String, CodingKey {
        case category
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .moveToFolder(folderRole, folderName):
            try container.encode("move_to_folder", forKey: .action)
            var params = container.nestedContainer(keyedBy: MoveParamsKeys.self, forKey: .params)
            try params.encodeIfPresent(folderRole, forKey: .folderRole)
            try params.encodeIfPresent(folderName, forKey: .folderName)
        case .markRead:
            try container.encode("mark_read", forKey: .action)
        case .star:
            try container.encode("star", forKey: .action)
        case let .addLabel(label):
            try container.encode("add_label", forKey: .action)
            var params = container.nestedContainer(keyedBy: LabelParamsKeys.self, forKey: .params)
            try params.encode(label, forKey: .label)
        case let .setCategory(category):
            try container.encode("set_category", forKey: .action)
            var params = container.nestedContainer(keyedBy: CategoryParamsKeys.self, forKey: .params)
            try params.encode(category, forKey: .category)
        case .skipNotification:
            try container.encode("skip_notification", forKey: .action)
        case .markSpam:
            try container.encode("mark_spam", forKey: .action)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let action = try container.decode(String.self, forKey: .action)
        switch action {
        case "move_to_folder":
            let params = try container.nestedContainer(keyedBy: MoveParamsKeys.self, forKey: .params)
            self = .moveToFolder(
                folderRole: try params.decodeIfPresent(FolderRole.self, forKey: .folderRole),
                folderName: try params.decodeIfPresent(String.self, forKey: .folderName)
            )
        case "mark_read": self = .markRead
        case "star": self = .star
        case "add_label":
            let params = try container.nestedContainer(keyedBy: LabelParamsKeys.self, forKey: .params)
            self = .addLabel(label: try params.decode(String.self, forKey: .label))
        case "set_category":
            let params = try container.nestedContainer(keyedBy: CategoryParamsKeys.self, forKey: .params)
            self = .setCategory(category: try params.decode(MessageCategory.self, forKey: .category))
        case "skip_notification": self = .skipNotification
        case "mark_spam": self = .markSpam
        default:
            throw DecodingError.dataCorruptedError(forKey: .action, in: container, debugDescription: "Unknown rule action: \(action)")
        }
    }
}

public struct RuleDefinition: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var enabled: Bool
    public var priority: Int32
    public var accountId: String?
    public var stopProcessing: Bool
    public var condition: RuleConditionGroup
    public var actions: [RuleAction]
    public var createdAt: Date
    public var updatedAt: Date

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, priority, condition, actions
        case accountId = "account_id"
        case stopProcessing = "stop_processing"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
    }

    public init(
        id: String,
        name: String,
        enabled: Bool = true,
        priority: Int32 = 10,
        accountId: String? = nil,
        stopProcessing: Bool = false,
        condition: RuleConditionGroup,
        actions: [RuleAction],
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.priority = priority
        self.accountId = accountId
        self.stopProcessing = stopProcessing
        self.condition = condition
        self.actions = actions
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public struct BackfillRequest: Codable, Equatable, Sendable {
    public var ruleId: String
    public var accountId: String?
    public var batchSize: UInt32
    public var dryRun: Bool

    enum CodingKeys: String, CodingKey {
        case ruleId = "rule_id"
        case accountId = "account_id"
        case batchSize = "batch_size"
        case dryRun = "dry_run"
    }

    public init(ruleId: String, accountId: String? = nil, batchSize: UInt32 = 500, dryRun: Bool = false) {
        self.ruleId = ruleId
        self.accountId = accountId
        self.batchSize = batchSize
        self.dryRun = dryRun
    }
}

public struct BackfillResult: Codable, Equatable, Sendable {
    public let ruleId: String
    public let scannedCount: UInt64
    public let matchedCount: UInt64
    public let modifiedCount: UInt64
    public let dryRun: Bool

    enum CodingKeys: String, CodingKey {
        case ruleId = "rule_id"
        case scannedCount = "scanned_count"
        case matchedCount = "matched_count"
        case modifiedCount = "modified_count"
        case dryRun = "dry_run"
    }

    public init(ruleId: String, scannedCount: UInt64, matchedCount: UInt64, modifiedCount: UInt64, dryRun: Bool) {
        self.ruleId = ruleId
        self.scannedCount = scannedCount
        self.matchedCount = matchedCount
        self.modifiedCount = modifiedCount
        self.dryRun = dryRun
    }
}

// MARK: - Search

public enum SearchFilter: Codable, Equatable, Sendable {
    case from(String)
    case to(String)
    case subject(String)
    case hasAttachment(Bool)
    case after(Date)
    case before(Date)
    case messageType(MessageCategory)
    case account(String)
    case unread(Bool)
    case folder(String)

    private enum CodingKeys: String, CodingKey {
        case filter, value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .from(v): try container.encode("from", forKey: .filter); try container.encode(v, forKey: .value)
        case let .to(v): try container.encode("to", forKey: .filter); try container.encode(v, forKey: .value)
        case let .subject(v): try container.encode("subject", forKey: .filter); try container.encode(v, forKey: .value)
        case let .hasAttachment(v): try container.encode("has_attachment", forKey: .filter); try container.encode(v, forKey: .value)
        case let .after(v): try container.encode("after", forKey: .filter); try container.encode(v, forKey: .value)
        case let .before(v): try container.encode("before", forKey: .filter); try container.encode(v, forKey: .value)
        case let .messageType(v): try container.encode("message_type", forKey: .filter); try container.encode(v, forKey: .value)
        case let .account(v): try container.encode("account", forKey: .filter); try container.encode(v, forKey: .value)
        case let .unread(v): try container.encode("unread", forKey: .filter); try container.encode(v, forKey: .value)
        case let .folder(v): try container.encode("folder", forKey: .filter); try container.encode(v, forKey: .value)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let filter = try container.decode(String.self, forKey: .filter)
        switch filter {
        case "from": self = .from(try container.decode(String.self, forKey: .value))
        case "to": self = .to(try container.decode(String.self, forKey: .value))
        case "subject": self = .subject(try container.decode(String.self, forKey: .value))
        case "has_attachment": self = .hasAttachment(try container.decode(Bool.self, forKey: .value))
        case "after": self = .after(try container.decode(Date.self, forKey: .value))
        case "before": self = .before(try container.decode(Date.self, forKey: .value))
        case "message_type": self = .messageType(try container.decode(MessageCategory.self, forKey: .value))
        case "account": self = .account(try container.decode(String.self, forKey: .value))
        case "unread": self = .unread(try container.decode(Bool.self, forKey: .value))
        case "folder": self = .folder(try container.decode(String.self, forKey: .value))
        default:
            throw DecodingError.dataCorruptedError(forKey: .filter, in: container, debugDescription: "Unknown search filter: \(filter)")
        }
    }
}

public indirect enum QueryNode: Codable, Equatable, Sendable {
    case term(String)
    case phrase(String)
    case filter(SearchFilter)
    case not(QueryNode)
    case and([QueryNode])
    case or([QueryNode])

    private enum CodingKeys: String, CodingKey {
        case node, value
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .term(v): try container.encode("term", forKey: .node); try container.encode(v, forKey: .value)
        case let .phrase(v): try container.encode("phrase", forKey: .node); try container.encode(v, forKey: .value)
        case let .filter(v): try container.encode("filter", forKey: .node); try container.encode(v, forKey: .value)
        case let .not(v): try container.encode("not", forKey: .node); try container.encode(v, forKey: .value)
        case let .and(v): try container.encode("and", forKey: .node); try container.encode(v, forKey: .value)
        case let .or(v): try container.encode("or", forKey: .node); try container.encode(v, forKey: .value)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let node = try container.decode(String.self, forKey: .node)
        switch node {
        case "term": self = .term(try container.decode(String.self, forKey: .value))
        case "phrase": self = .phrase(try container.decode(String.self, forKey: .value))
        case "filter": self = .filter(try container.decode(SearchFilter.self, forKey: .value))
        case "not": self = .not(try container.decode(QueryNode.self, forKey: .value))
        case "and": self = .and(try container.decode([QueryNode].self, forKey: .value))
        case "or": self = .or(try container.decode([QueryNode].self, forKey: .value))
        default:
            throw DecodingError.dataCorruptedError(forKey: .node, in: container, debugDescription: "Unknown query node: \(node)")
        }
    }
}

public struct ParsedSearchQuery: Codable, Equatable, Sendable {
    public var raw: String
    public var root: QueryNode?
    public var filters: [SearchFilter]
    public var freeText: [String]

    enum CodingKeys: String, CodingKey {
        case raw, root, filters
        case freeText = "free_text"
    }

    public init(raw: String, root: QueryNode? = nil, filters: [SearchFilter] = [], freeText: [String] = []) {
        self.raw = raw
        self.root = root
        self.filters = filters
        self.freeText = freeText
    }
}

public struct SearchRequest: Codable, Equatable, Sendable {
    public var query: String
    public var accountId: String?
    public var limit: UInt32
    public var offset: UInt32
    public var highlight: Bool

    enum CodingKeys: String, CodingKey {
        case query, limit, offset, highlight
        case accountId = "account_id"
    }

    public init(query: String, accountId: String? = nil, limit: UInt32 = 30, offset: UInt32 = 0, highlight: Bool = true) {
        self.query = query
        self.accountId = accountId
        self.limit = limit
        self.offset = offset
        self.highlight = highlight
    }
}

public struct SearchHit: Codable, Equatable, Identifiable, Sendable {
    public var id: String { message.id }
    public var message: MessageSummary
    public var score: Float
    public var highlightedSubject: String?
    public var highlightedSnippet: String
    public var matchedFields: [String]

    enum CodingKeys: String, CodingKey {
        case message, score
        case highlightedSubject = "highlighted_subject"
        case highlightedSnippet = "highlighted_snippet"
        case matchedFields = "matched_fields"
    }

    public init(
        message: MessageSummary,
        score: Float,
        highlightedSubject: String? = nil,
        highlightedSnippet: String,
        matchedFields: [String] = []
    ) {
        self.message = message
        self.score = score
        self.highlightedSubject = highlightedSubject
        self.highlightedSnippet = highlightedSnippet
        self.matchedFields = matchedFields
    }
}

public struct SearchResponse: Codable, Equatable, Sendable {
    public var hits: [SearchHit]
    public var totalHits: UInt64
    public var tookMs: UInt64
    public var parsedQuery: ParsedSearchQuery

    enum CodingKeys: String, CodingKey {
        case hits
        case totalHits = "total_hits"
        case tookMs = "took_ms"
        case parsedQuery = "parsed_query"
    }

    public init(hits: [SearchHit], totalHits: UInt64, tookMs: UInt64, parsedQuery: ParsedSearchQuery) {
        self.hits = hits
        self.totalHits = totalHits
        self.tookMs = tookMs
        self.parsedQuery = parsedQuery
    }
}

// MARK: - Realtime Events

public enum SyncPhase: String, Codable, Equatable, Sendable {
    case headersFast = "headers_fast"
    case bodiesBackfill = "bodies_backfill"
    case incremental
    case idlePush = "idle_push"
}

public enum CoreEvent: Codable, Equatable, Sendable {
    case syncStarted(accountId: String, phase: SyncPhase)
    case syncProgress(accountId: String, folderId: String?, fetched: UInt32, totalHint: UInt32?, phase: SyncPhase)
    case syncCompleted(accountId: String, newMessages: UInt32, updatedMessages: UInt32, phase: SyncPhase)
    case syncFailed(accountId: String, error: String, authExpired: Bool)
    case messagesChanged(accountId: String, folderId: String?, messageIds: [String])
    case extractionDetected(messageId: String, extraction: ExtractionResult)
    case ruleBackfillProgress(ruleId: String, scanned: UInt64, matched: UInt64, done: Bool)
    case sendCompleted(accountId: String, remoteId: String?, localRef: String)
    case sendFailed(accountId: String, localRef: String, error: String)
    case oauthTokensRefreshed(accountId: String, accessToken: String, refreshToken: String?, expiresAt: Date?, scope: String?)
    case coreLog(level: String, target: String, message: String)

    private enum CodingKeys: String, CodingKey {
        case type, payload
    }

    private enum PayloadKeys: String, CodingKey {
        case accountId = "account_id"
        case phase
        case folderId = "folder_id"
        case fetched
        case totalHint = "total_hint"
        case newMessages = "new_messages"
        case updatedMessages = "updated_messages"
        case error
        case authExpired = "auth_expired"
        case messageIds = "message_ids"
        case messageId = "message_id"
        case extraction
        case ruleId = "rule_id"
        case scanned, matched, done
        case remoteId = "remote_id"
        case localRef = "local_ref"
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case scope
        case level, target, message
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .syncStarted(accountId, phase):
            try container.encode("sync_started", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(phase, forKey: .phase)
        case let .syncProgress(accountId, folderId, fetched, totalHint, phase):
            try container.encode("sync_progress", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encodeIfPresent(folderId, forKey: .folderId)
            try p.encode(fetched, forKey: .fetched)
            try p.encodeIfPresent(totalHint, forKey: .totalHint)
            try p.encode(phase, forKey: .phase)
        case let .syncCompleted(accountId, newMessages, updatedMessages, phase):
            try container.encode("sync_completed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(newMessages, forKey: .newMessages)
            try p.encode(updatedMessages, forKey: .updatedMessages)
            try p.encode(phase, forKey: .phase)
        case let .syncFailed(accountId, error, authExpired):
            try container.encode("sync_failed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(error, forKey: .error)
            try p.encode(authExpired, forKey: .authExpired)
        case let .messagesChanged(accountId, folderId, messageIds):
            try container.encode("messages_changed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encodeIfPresent(folderId, forKey: .folderId)
            try p.encode(messageIds, forKey: .messageIds)
        case let .extractionDetected(messageId, extraction):
            try container.encode("extraction_detected", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(messageId, forKey: .messageId)
            try p.encode(extraction, forKey: .extraction)
        case let .ruleBackfillProgress(ruleId, scanned, matched, done):
            try container.encode("rule_backfill_progress", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(ruleId, forKey: .ruleId)
            try p.encode(scanned, forKey: .scanned)
            try p.encode(matched, forKey: .matched)
            try p.encode(done, forKey: .done)
        case let .sendCompleted(accountId, remoteId, localRef):
            try container.encode("send_completed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encodeIfPresent(remoteId, forKey: .remoteId)
            try p.encode(localRef, forKey: .localRef)
        case let .sendFailed(accountId, localRef, error):
            try container.encode("send_failed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(localRef, forKey: .localRef)
            try p.encode(error, forKey: .error)
        case let .oauthTokensRefreshed(accountId, accessToken, refreshToken, expiresAt, scope):
            try container.encode("oauth_tokens_refreshed", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(accessToken, forKey: .accessToken)
            try p.encodeIfPresent(refreshToken, forKey: .refreshToken)
            try p.encodeIfPresent(expiresAt, forKey: .expiresAt)
            try p.encodeIfPresent(scope, forKey: .scope)
        case let .coreLog(level, target, message):
            try container.encode("core_log", forKey: .type)
            var p = container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
            try p.encode(level, forKey: .level)
            try p.encode(target, forKey: .target)
            try p.encode(message, forKey: .message)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        let p = try container.nestedContainer(keyedBy: PayloadKeys.self, forKey: .payload)
        switch type {
        case "sync_started":
            self = .syncStarted(
                accountId: try p.decode(String.self, forKey: .accountId),
                phase: try p.decode(SyncPhase.self, forKey: .phase)
            )
        case "sync_progress":
            self = .syncProgress(
                accountId: try p.decode(String.self, forKey: .accountId),
                folderId: try p.decodeIfPresent(String.self, forKey: .folderId),
                fetched: try p.decode(UInt32.self, forKey: .fetched),
                totalHint: try p.decodeIfPresent(UInt32.self, forKey: .totalHint),
                phase: try p.decode(SyncPhase.self, forKey: .phase)
            )
        case "sync_completed":
            self = .syncCompleted(
                accountId: try p.decode(String.self, forKey: .accountId),
                newMessages: try p.decode(UInt32.self, forKey: .newMessages),
                updatedMessages: try p.decode(UInt32.self, forKey: .updatedMessages),
                phase: try p.decode(SyncPhase.self, forKey: .phase)
            )
        case "sync_failed":
            self = .syncFailed(
                accountId: try p.decode(String.self, forKey: .accountId),
                error: try p.decode(String.self, forKey: .error),
                authExpired: try p.decode(Bool.self, forKey: .authExpired)
            )
        case "messages_changed":
            self = .messagesChanged(
                accountId: try p.decode(String.self, forKey: .accountId),
                folderId: try p.decodeIfPresent(String.self, forKey: .folderId),
                messageIds: try p.decode([String].self, forKey: .messageIds)
            )
        case "extraction_detected":
            self = .extractionDetected(
                messageId: try p.decode(String.self, forKey: .messageId),
                extraction: try p.decode(ExtractionResult.self, forKey: .extraction)
            )
        case "rule_backfill_progress":
            self = .ruleBackfillProgress(
                ruleId: try p.decode(String.self, forKey: .ruleId),
                scanned: try p.decode(UInt64.self, forKey: .scanned),
                matched: try p.decode(UInt64.self, forKey: .matched),
                done: try p.decode(Bool.self, forKey: .done)
            )
        case "send_completed":
            self = .sendCompleted(
                accountId: try p.decode(String.self, forKey: .accountId),
                remoteId: try p.decodeIfPresent(String.self, forKey: .remoteId),
                localRef: try p.decode(String.self, forKey: .localRef)
            )
        case "send_failed":
            self = .sendFailed(
                accountId: try p.decode(String.self, forKey: .accountId),
                localRef: try p.decode(String.self, forKey: .localRef),
                error: try p.decode(String.self, forKey: .error)
            )
        case "oauth_tokens_refreshed":
            self = .oauthTokensRefreshed(
                accountId: try p.decode(String.self, forKey: .accountId),
                accessToken: try p.decode(String.self, forKey: .accessToken),
                refreshToken: try p.decodeIfPresent(String.self, forKey: .refreshToken),
                expiresAt: try p.decodeIfPresent(Date.self, forKey: .expiresAt),
                scope: try p.decodeIfPresent(String.self, forKey: .scope)
            )
        case "core_log":
            self = .coreLog(
                level: try p.decode(String.self, forKey: .level),
                target: try p.decode(String.self, forKey: .target),
                message: try p.decode(String.self, forKey: .message)
            )
        default:
            throw DecodingError.dataCorruptedError(forKey: .type, in: container, debugDescription: "Unknown CoreEvent type: \(type)")
        }
    }
}

// MARK: - UI Navigation & Filtering Models

public enum SidebarView: Equatable, Hashable, Sendable {
    case unified
    case starred
    case snoozed
    case sent
    case archive
    case trash
    case otp
    case bill
    case logistics
    case account(String)
    case rules
}

public enum QuickFilterChip: String, CaseIterable, Equatable, Sendable {
    case all
    case unread
    case extracted
    case attachment

    public var title: String {
        switch self {
        case .all: return "全部"
        case .unread: return "未读"
        case .extracted: return "智能提取"
        case .attachment: return "含附件"
        }
    }
}
