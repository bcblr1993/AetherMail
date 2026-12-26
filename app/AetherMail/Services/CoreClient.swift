import Foundation
import AetherMailCore

// MARK: - RPC Command & Request Envelope

public enum RpcCommand: Equatable, Sendable {
    case ping
    case listAccounts
    case upsertAccount(account: AccountConfig)
    case deleteAccount(accountId: String)
    case listFolders(accountId: String)
    case listMessages(query: ListMessagesQuery)
    case listThreadMessages(threadId: String)
    case getMessage(messageId: String)
    case mutateMessages(messageIds: [String], mutation: MessageMutation)
    case getAttachmentBytes(attachmentId: String)
    case searchMessages(request: SearchRequest)
    case parseSearchQuery(query: String)
    case listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32)
    case listRules
    case upsertRule(rule: RuleDefinition)
    case deleteRule(ruleId: String)
    case runRuleBackfill(request: BackfillRequest)
    case syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool)
    case sendMessage(message: ComposeMessage, credentials: CredentialPayload, localRef: String)
    case beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?)
    case completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?)
    case flushPendingMutations(accountId: String, credentials: CredentialPayload)
    case startIdleWatch(accountId: String, credentials: CredentialPayload)
    case stopIdleWatch(accountId: String)
    case backfillHistory(accountId: String, credentials: CredentialPayload, beforeUid: UInt32?, pageToken: String?, batchLimit: UInt32, historyDays: UInt32?)
    case getStorageStats
    case compactStorage(reextractSmartData: Bool)
}

public struct RpcRequest: Equatable, Sendable {
    public let id: String
    public let command: RpcCommand

    public init(id: String = UUID().uuidString, command: RpcCommand) {
        self.id = id
        self.command = command
    }
}

private struct EncodedRpcRequest: Encodable {
    let id: String
    let command: RpcCommand

    enum CodingKeys: String, CodingKey {
        case id, method, params
    }

    private enum AccountParamsKeys: String, CodingKey { case account }
    private enum AccountIdParamsKeys: String, CodingKey { case accountId = "account_id" }
    private enum QueryParamsKeys: String, CodingKey { case query }
    private enum ThreadIdParamsKeys: String, CodingKey { case threadId = "thread_id" }
    private enum MessageIdParamsKeys: String, CodingKey { case messageId = "message_id" }
    private enum MutateParamsKeys: String, CodingKey { case messageIds = "message_ids", mutation }
    private enum AttachmentIdParamsKeys: String, CodingKey { case attachmentId = "attachment_id" }
    private enum RequestParamsKeys: String, CodingKey { case request }
    private enum ExtractionsParamsKeys: String, CodingKey {
        case accountId = "account_id", kind, limit, offset
    }
    private enum RuleParamsKeys: String, CodingKey { case rule }
    private enum RuleIdParamsKeys: String, CodingKey { case ruleId = "rule_id" }
    private enum SyncParamsKeys: String, CodingKey {
        case accountId = "account_id", credentials, fullSync = "full_sync"
    }
    private enum SendParamsKeys: String, CodingKey {
        case message, credentials, localRef = "local_ref"
    }
    private enum BeginPkceKeys: String, CodingKey {
        case provider, clientId = "client_id", redirectUri = "redirect_uri", authUrlOverride = "auth_url_override"
    }
    private enum CompletePkceKeys: String, CodingKey {
        case provider, clientId = "client_id", code, codeVerifier = "code_verifier", redirectUri = "redirect_uri", tokenUrlOverride = "token_url_override"
    }
    private enum CredsParamsKeys: String, CodingKey {
        case accountId = "account_id", credentials
    }
    private enum BackfillHistoryKeys: String, CodingKey {
        case accountId = "account_id", credentials, beforeUid = "before_uid", pageToken = "page_token", batchLimit = "batch_limit", historyDays = "history_days"
    }
    private enum CompactStorageKeys: String, CodingKey {
        case reextractSmartData = "reextract_smart_data"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)

        switch command {
        case .ping:
            try container.encode("ping", forKey: .method)
        case .listAccounts:
            try container.encode("list_accounts", forKey: .method)
        case let .upsertAccount(account):
            try container.encode("upsert_account", forKey: .method)
            var p = container.nestedContainer(keyedBy: AccountParamsKeys.self, forKey: .params)
            try p.encode(account, forKey: .account)
        case let .deleteAccount(accountId):
            try container.encode("delete_account", forKey: .method)
            var p = container.nestedContainer(keyedBy: AccountIdParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
        case let .listFolders(accountId):
            try container.encode("list_folders", forKey: .method)
            var p = container.nestedContainer(keyedBy: AccountIdParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
        case let .listMessages(query):
            try container.encode("list_messages", forKey: .method)
            var p = container.nestedContainer(keyedBy: QueryParamsKeys.self, forKey: .params)
            try p.encode(query, forKey: .query)
        case let .listThreadMessages(threadId):
            try container.encode("list_thread_messages", forKey: .method)
            var p = container.nestedContainer(keyedBy: ThreadIdParamsKeys.self, forKey: .params)
            try p.encode(threadId, forKey: .threadId)
        case let .getMessage(messageId):
            try container.encode("get_message", forKey: .method)
            var p = container.nestedContainer(keyedBy: MessageIdParamsKeys.self, forKey: .params)
            try p.encode(messageId, forKey: .messageId)
        case let .mutateMessages(messageIds, mutation):
            try container.encode("mutate_messages", forKey: .method)
            var p = container.nestedContainer(keyedBy: MutateParamsKeys.self, forKey: .params)
            try p.encode(messageIds, forKey: .messageIds)
            try p.encode(mutation, forKey: .mutation)
        case let .getAttachmentBytes(attachmentId):
            try container.encode("get_attachment_bytes", forKey: .method)
            var p = container.nestedContainer(keyedBy: AttachmentIdParamsKeys.self, forKey: .params)
            try p.encode(attachmentId, forKey: .attachmentId)
        case let .searchMessages(request):
            try container.encode("search_messages", forKey: .method)
            var p = container.nestedContainer(keyedBy: RequestParamsKeys.self, forKey: .params)
            try p.encode(request, forKey: .request)
        case let .parseSearchQuery(query):
            try container.encode("parse_search_query", forKey: .method)
            var p = container.nestedContainer(keyedBy: QueryParamsKeys.self, forKey: .params)
            try p.encode(query, forKey: .query)
        case let .listExtractions(accountId, kind, limit, offset):
            try container.encode("list_extractions", forKey: .method)
            var p = container.nestedContainer(keyedBy: ExtractionsParamsKeys.self, forKey: .params)
            try p.encodeIfPresent(accountId, forKey: .accountId)
            try p.encodeIfPresent(kind, forKey: .kind)
            try p.encode(limit, forKey: .limit)
            try p.encode(offset, forKey: .offset)
        case .listRules:
            try container.encode("list_rules", forKey: .method)
        case let .upsertRule(rule):
            try container.encode("upsert_rule", forKey: .method)
            var p = container.nestedContainer(keyedBy: RuleParamsKeys.self, forKey: .params)
            try p.encode(rule, forKey: .rule)
        case let .deleteRule(ruleId):
            try container.encode("delete_rule", forKey: .method)
            var p = container.nestedContainer(keyedBy: RuleIdParamsKeys.self, forKey: .params)
            try p.encode(ruleId, forKey: .ruleId)
        case let .runRuleBackfill(request):
            try container.encode("run_rule_backfill", forKey: .method)
            var p = container.nestedContainer(keyedBy: RequestParamsKeys.self, forKey: .params)
            try p.encode(request, forKey: .request)
        case let .syncAccount(accountId, credentials, fullSync):
            try container.encode("sync_account", forKey: .method)
            var p = container.nestedContainer(keyedBy: SyncParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(credentials, forKey: .credentials)
            try p.encode(fullSync, forKey: .fullSync)
        case let .sendMessage(message, credentials, localRef):
            try container.encode("send_message", forKey: .method)
            var p = container.nestedContainer(keyedBy: SendParamsKeys.self, forKey: .params)
            try p.encode(message, forKey: .message)
            try p.encode(credentials, forKey: .credentials)
            try p.encode(localRef, forKey: .localRef)
        case let .beginOAuth2Pkce(provider, clientId, redirectUri, authUrlOverride):
            try container.encode("begin_o_auth2_pkce", forKey: .method)
            var p = container.nestedContainer(keyedBy: BeginPkceKeys.self, forKey: .params)
            try p.encode(provider, forKey: .provider)
            try p.encode(clientId, forKey: .clientId)
            try p.encode(redirectUri, forKey: .redirectUri)
            try p.encodeIfPresent(authUrlOverride, forKey: .authUrlOverride)
        case let .completeOAuth2Pkce(provider, clientId, code, codeVerifier, redirectUri, tokenUrlOverride):
            try container.encode("complete_o_auth2_pkce", forKey: .method)
            var p = container.nestedContainer(keyedBy: CompletePkceKeys.self, forKey: .params)
            try p.encode(provider, forKey: .provider)
            try p.encode(clientId, forKey: .clientId)
            try p.encode(code, forKey: .code)
            try p.encode(codeVerifier, forKey: .codeVerifier)
            try p.encode(redirectUri, forKey: .redirectUri)
            try p.encodeIfPresent(tokenUrlOverride, forKey: .tokenUrlOverride)
        case let .flushPendingMutations(accountId, credentials):
            try container.encode("flush_pending_mutations", forKey: .method)
            var p = container.nestedContainer(keyedBy: CredsParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(credentials, forKey: .credentials)
        case let .startIdleWatch(accountId, credentials):
            try container.encode("start_idle_watch", forKey: .method)
            var p = container.nestedContainer(keyedBy: CredsParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(credentials, forKey: .credentials)
        case let .stopIdleWatch(accountId):
            try container.encode("stop_idle_watch", forKey: .method)
            var p = container.nestedContainer(keyedBy: AccountIdParamsKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
        case let .backfillHistory(accountId, credentials, beforeUid, pageToken, batchLimit, historyDays):
            try container.encode("backfill_history", forKey: .method)
            var p = container.nestedContainer(keyedBy: BackfillHistoryKeys.self, forKey: .params)
            try p.encode(accountId, forKey: .accountId)
            try p.encode(credentials, forKey: .credentials)
            try p.encodeIfPresent(beforeUid, forKey: .beforeUid)
            try p.encodeIfPresent(pageToken, forKey: .pageToken)
            try p.encode(batchLimit, forKey: .batchLimit)
            try p.encodeIfPresent(historyDays, forKey: .historyDays)
        case .getStorageStats:
            try container.encode("get_storage_stats", forKey: .method)
        case let .compactStorage(reextractSmartData):
            try container.encode("compact_storage", forKey: .method)
            var p = container.nestedContainer(keyedBy: CompactStorageKeys.self, forKey: .params)
            try p.encode(reextractSmartData, forKey: .reextractSmartData)
        }
    }
}

public enum CoreClientError: Error, LocalizedError, Equatable, Sendable {
    case notInitialized
    case initializationFailed(String)
    case rpcError(RpcError)
    case encodingFailed(String)
    case decodingFailed(String)
    case unimplemented

    public var errorDescription: String? {
        switch self {
        case .notInitialized:
            return "Rust 核心引擎尚未初始化"
        case let .initializationFailed(msg):
            return "核心引擎初始化失败：\(msg)"
        case let .rpcError(err):
            return err.message
        case let .encodingFailed(msg):
            return "请求编码失败：\(msg)"
        case let .decodingFailed(msg):
            return "响应解码失败：\(msg)"
        case .unimplemented:
            return "该功能尚未实现"
        }
    }
}

// MARK: - CoreClient Protocol

public protocol CoreClientProtocol: Sendable {
    func ping() async throws -> PingResult
    func listAccounts() async throws -> [AccountConfig]
    func upsertAccount(_ account: AccountConfig) async throws -> AccountConfig
    func deleteAccount(accountId: String) async throws
    func listFolders(accountId: String) async throws -> [Folder]
    func listMessages(_ query: ListMessagesQuery) async throws -> MessagePage
    func listThreadMessages(threadId: String) async throws -> [MessageSummary]
    func getMessage(messageId: String) async throws -> MessageDetail
    func mutateMessages(messageIds: [String], mutation: MessageMutation) async throws
    func toggleStar(messageId: String, starred: Bool) async throws
    func archiveMessages(messageIds: [String], archiveFolderId: String?) async throws
    func getAttachmentBytes(attachmentId: String) async throws -> AttachmentBytesResult
    func searchMessages(_ request: SearchRequest) async throws -> SearchResponse
    func parseSearchQuery(_ query: String) async throws -> ParsedSearchQuery
    func listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32) async throws -> [ExtractionResult]
    func listRules() async throws -> [RuleDefinition]
    func saveRule(_ rule: RuleDefinition) async throws -> RuleDefinition
    func deleteRule(ruleId: String) async throws
    func runRuleBackfill(_ request: BackfillRequest) async throws -> BackfillResult
    func syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool) async throws
    func sendMessage(_ message: ComposeMessage, credentials: CredentialPayload, localRef: String) async throws
    func beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?) async throws -> OAuth2BeginResult
    func completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?) async throws -> OAuth2TokenResult
    func flushPendingMutations(accountId: String, credentials: CredentialPayload) async throws -> FlushMutationsResult
    func startIdleWatch(accountId: String, credentials: CredentialPayload) async throws
    func stopIdleWatch(accountId: String) async throws
    func backfillHistory(accountId: String, credentials: CredentialPayload, beforeUid: UInt32?, pageToken: String?, batchLimit: UInt32, historyDays: UInt32?) async throws -> BackfillHistoryResult
    func getStorageStats() async throws -> StorageStats
    func compactStorage(reextractSmartData: Bool) async throws -> CompactStorageResult
    func pollEvents(maxEvents: UInt32) async throws -> [CoreEvent]
    func eventStream(pollIntervalNanoseconds: UInt64) -> AsyncStream<CoreEvent>
    func eventBatchStream(pollIntervalNanoseconds: UInt64) -> AsyncStream<[CoreEvent]>
}

public extension CoreClientProtocol {
    func eventBatchStream(pollIntervalNanoseconds: UInt64) -> AsyncStream<[CoreEvent]> {
        AsyncStream { continuation in
            let task = Task {
                for await event in eventStream(pollIntervalNanoseconds: pollIntervalNanoseconds) {
                    if Task.isCancelled { break }
                    continuation.yield([event])
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    func listThreadMessages(threadId: String) async throws -> [MessageSummary] {
        []
    }

    func flushPendingMutations(accountId: String, credentials: CredentialPayload) async throws -> FlushMutationsResult {
        FlushMutationsResult(flushed: 0, remaining: 0)
    }

    func startIdleWatch(accountId: String, credentials: CredentialPayload) async throws {}

    func stopIdleWatch(accountId: String) async throws {}

    func backfillHistory(accountId: String, credentials: CredentialPayload, beforeUid: UInt32?, pageToken: String?, batchLimit: UInt32, historyDays: UInt32?) async throws -> BackfillHistoryResult {
        BackfillHistoryResult(fetchedCount: 0, oldestUid: nil, nextPageToken: nil, hasMore: false, totalRemoteHint: nil)
    }

    func compactStorage(reextractSmartData: Bool) async throws -> CompactStorageResult {
        CompactStorageResult()
    }
}

// MARK: - Thread-Safe C FFI Handle Box

private final class CoreHandleBox: @unchecked Sendable {
    let pointer: OpaquePointer

    init(config: CoreConfig) throws {
        let encoder = CoreJSON.makeEncoder()
        let configData: Data
        do {
            configData = try encoder.encode(config)
        } catch {
            throw CoreClientError.encodingFailed(error.localizedDescription)
        }
        guard let configStr = String(data: configData, encoding: .utf8) else {
            throw CoreClientError.encodingFailed("UTF-8 encoding failed for CoreConfig")
        }

        var errorPtr: UnsafeMutablePointer<CChar>?
        let handle = configStr.withCString { cStr in
            aether_create(cStr, &errorPtr)
        }

        if let err = errorPtr {
            let message = String(cString: err)
            aether_free_string(err)
            if handle == nil {
                throw CoreClientError.initializationFailed(message)
            }
        }

        guard let validHandle = handle else {
            throw CoreClientError.initializationFailed("aether_create returned NULL")
        }
        self.pointer = validHandle
    }

    func invoke(requestJSON: String) throws -> Data {
        let rawPtr: UnsafeMutablePointer<CChar>? = requestJSON.withCString { cStr in
            aether_invoke(pointer, cStr)
        }
        guard let ptr = rawPtr else {
            throw CoreClientError.decodingFailed("aether_invoke returned NULL")
        }
        defer { aether_free_string(ptr) }
        let jsonString = String(cString: ptr)
        guard let data = jsonString.data(using: .utf8) else {
            throw CoreClientError.decodingFailed("Invalid UTF-8 returned from aether_invoke")
        }
        return data
    }

    func pollEvents(maxEvents: UInt32) throws -> Data {
        guard let ptr = aether_poll_events(pointer, maxEvents) else {
            return Data("[]".utf8)
        }
        defer { aether_free_string(ptr) }
        let jsonString = String(cString: ptr)
        return Data(jsonString.utf8)
    }

    func waitEvents(maxEvents: UInt32, timeoutMs: UInt32) throws -> Data {
        guard let ptr = aether_wait_events(pointer, maxEvents, timeoutMs) else {
            return Data("[]".utf8)
        }
        defer { aether_free_string(ptr) }
        let jsonString = String(cString: ptr)
        return Data(jsonString.utf8)
    }

    deinit {
        aether_destroy(pointer)
    }
}

// MARK: - Live FFI Client

public final class AetherCoreClient: CoreClientProtocol, Sendable {
    public let config: CoreConfig
    private let handleBox: CoreHandleBox
    private let interactiveQueue = DispatchQueue(label: "com.aethermail.ffi.interactive", qos: .userInitiated, attributes: .concurrent)
    private let backgroundSyncQueue = DispatchQueue(label: "com.aethermail.ffi.sync", qos: .utility, attributes: .concurrent)
    private let eventWaitQueue = DispatchQueue(label: "com.aethermail.ffi.events", qos: .utility)

    public init(config: CoreConfig) throws {
        self.config = config
        self.handleBox = try CoreHandleBox(config: config)
    }

    public static func encodeRequest(_ request: RpcRequest) throws -> Data {
        do {
            return try CoreJSON.makeEncoder().encode(EncodedRpcRequest(id: request.id, command: request.command))
        } catch {
            throw CoreClientError.encodingFailed(error.localizedDescription)
        }
    }

    public static func decodeResponse<T: Codable & Sendable>(_ type: T.Type, from data: Data) throws -> RpcResponse<T> {
        do {
            return try CoreJSON.makeDecoder().decode(RpcResponse<T>.self, from: data)
        } catch {
            throw CoreClientError.decodingFailed(error.localizedDescription)
        }
    }

    private func queue(for command: RpcCommand) -> DispatchQueue {
        switch command {
        case .syncAccount,
             .backfillHistory,
             .flushPendingMutations,
             .sendMessage,
             .startIdleWatch,
             .stopIdleWatch,
             .runRuleBackfill,
             .compactStorage:
            return backgroundSyncQueue
        case .ping,
             .listAccounts,
             .upsertAccount,
             .deleteAccount,
             .listFolders,
             .listMessages,
             .listThreadMessages,
             .getMessage,
             .mutateMessages,
             .getAttachmentBytes,
             .searchMessages,
             .parseSearchQuery,
             .listExtractions,
             .listRules,
             .upsertRule,
             .deleteRule,
             .beginOAuth2Pkce,
             .completeOAuth2Pkce,
             .getStorageStats:
            return interactiveQueue
        }
    }

    public func invokeRaw(_ request: RpcRequest) async throws -> Data {
        let data = try Self.encodeRequest(request)
        guard let requestString = String(data: data, encoding: .utf8) else {
            throw CoreClientError.encodingFailed("Request JSON is not valid UTF-8")
        }
        let box = self.handleBox
        let targetQueue = queue(for: request.command)
        return try await withCheckedThrowingContinuation { continuation in
            targetQueue.async {
                do {
                    let responseData = try box.invoke(requestJSON: requestString)
                    continuation.resume(returning: responseData)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func invoke<T: Codable & Sendable>(_ command: RpcCommand, as type: T.Type) async throws -> T {
        let req = RpcRequest(command: command)
        let data = try await invokeRaw(req)
        let envelope = try Self.decodeResponse(type, from: data)
        if envelope.ok {
            if let result = envelope.result {
                return result
            }
            if T.self == EmptyResult.self, let empty = EmptyResult() as? T {
                return empty
            }
            throw CoreClientError.decodingFailed("Missing result in successful RPC response")
        }
        if let err = envelope.error {
            throw CoreClientError.rpcError(err)
        }
        throw CoreClientError.rpcError(RpcError(code: .internalError, message: "Unknown RPC failure", retryable: false))
    }

    private struct AnyIgnoredJSON: Codable, Sendable {
        init() {}
        init(from decoder: Decoder) throws {
            _ = try? decoder.singleValueContainer()
        }
        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            try c.encodeNil()
        }
    }

    private func invokeVoid(_ command: RpcCommand) async throws {
        let req = RpcRequest(command: command)
        let data = try await invokeRaw(req)
        let envelope = try Self.decodeResponse(AnyIgnoredJSON.self, from: data)
        if envelope.ok {
            return
        }
        if let err = envelope.error {
            throw CoreClientError.rpcError(err)
        }
        throw CoreClientError.rpcError(RpcError(code: .internalError, message: "Unknown RPC failure", retryable: false))
    }

    public func ping() async throws -> PingResult {
        try await invoke(.ping, as: PingResult.self)
    }

    public func listAccounts() async throws -> [AccountConfig] {
        try await invoke(.listAccounts, as: [AccountConfig].self)
    }

    public func upsertAccount(_ account: AccountConfig) async throws -> AccountConfig {
        try await invoke(.upsertAccount(account: account), as: AccountConfig.self)
    }

    public func deleteAccount(accountId: String) async throws {
        try await invokeVoid(.deleteAccount(accountId: accountId))
    }

    public func listFolders(accountId: String) async throws -> [Folder] {
        try await invoke(.listFolders(accountId: accountId), as: [Folder].self)
    }

    public func listMessages(_ query: ListMessagesQuery) async throws -> MessagePage {
        try await invoke(.listMessages(query: query), as: MessagePage.self)
    }

    public func listThreadMessages(threadId: String) async throws -> [MessageSummary] {
        try await invoke(.listThreadMessages(threadId: threadId), as: [MessageSummary].self)
    }

    public func getMessage(messageId: String) async throws -> MessageDetail {
        try await invoke(.getMessage(messageId: messageId), as: MessageDetail.self)
    }

    public func mutateMessages(messageIds: [String], mutation: MessageMutation) async throws {
        try await invokeVoid(.mutateMessages(messageIds: messageIds, mutation: mutation))
    }

    public func toggleStar(messageId: String, starred: Bool) async throws {
        try await mutateMessages(messageIds: [messageId], mutation: .markStarred(starred))
    }

    public func archiveMessages(messageIds: [String], archiveFolderId: String?) async throws {
        try await mutateMessages(messageIds: messageIds, mutation: .moveToFolder(folderId: archiveFolderId ?? "archive"))
    }

    public func getAttachmentBytes(attachmentId: String) async throws -> AttachmentBytesResult {
        try await invoke(.getAttachmentBytes(attachmentId: attachmentId), as: AttachmentBytesResult.self)
    }

    public func searchMessages(_ request: SearchRequest) async throws -> SearchResponse {
        try await invoke(.searchMessages(request: request), as: SearchResponse.self)
    }

    public func parseSearchQuery(_ query: String) async throws -> ParsedSearchQuery {
        try await invoke(.parseSearchQuery(query: query), as: ParsedSearchQuery.self)
    }

    public func listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32) async throws -> [ExtractionResult] {
        try await invoke(.listExtractions(accountId: accountId, kind: kind, limit: limit, offset: offset), as: [ExtractionResult].self)
    }

    public func listRules() async throws -> [RuleDefinition] {
        try await invoke(.listRules, as: [RuleDefinition].self)
    }

    public func saveRule(_ rule: RuleDefinition) async throws -> RuleDefinition {
        try await invoke(.upsertRule(rule: rule), as: RuleDefinition.self)
    }

    public func deleteRule(ruleId: String) async throws {
        try await invokeVoid(.deleteRule(ruleId: ruleId))
    }

    public func runRuleBackfill(_ request: BackfillRequest) async throws -> BackfillResult {
        try await invoke(.runRuleBackfill(request: request), as: BackfillResult.self)
    }

    public func syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool) async throws {
        try await invokeVoid(.syncAccount(accountId: accountId, credentials: credentials, fullSync: fullSync))
    }

    public func sendMessage(_ message: ComposeMessage, credentials: CredentialPayload, localRef: String) async throws {
        try await invokeVoid(.sendMessage(message: message, credentials: credentials, localRef: localRef))
    }

    public func beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?) async throws -> OAuth2BeginResult {
        try await invoke(.beginOAuth2Pkce(provider: provider, clientId: clientId, redirectUri: redirectUri, authUrlOverride: authUrlOverride), as: OAuth2BeginResult.self)
    }

    public func completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?) async throws -> OAuth2TokenResult {
        try await invoke(.completeOAuth2Pkce(provider: provider, clientId: clientId, code: code, codeVerifier: codeVerifier, redirectUri: redirectUri, tokenUrlOverride: tokenUrlOverride), as: OAuth2TokenResult.self)
    }

    public func flushPendingMutations(accountId: String, credentials: CredentialPayload) async throws -> FlushMutationsResult {
        try await invoke(.flushPendingMutations(accountId: accountId, credentials: credentials), as: FlushMutationsResult.self)
    }

    public func startIdleWatch(accountId: String, credentials: CredentialPayload) async throws {
        try await invokeVoid(.startIdleWatch(accountId: accountId, credentials: credentials))
    }

    public func stopIdleWatch(accountId: String) async throws {
        try await invokeVoid(.stopIdleWatch(accountId: accountId))
    }

    public func backfillHistory(accountId: String, credentials: CredentialPayload, beforeUid: UInt32?, pageToken: String?, batchLimit: UInt32, historyDays: UInt32?) async throws -> BackfillHistoryResult {
        try await invoke(.backfillHistory(accountId: accountId, credentials: credentials, beforeUid: beforeUid, pageToken: pageToken, batchLimit: batchLimit, historyDays: historyDays), as: BackfillHistoryResult.self)
    }

    public func getStorageStats() async throws -> StorageStats {
        try await invoke(.getStorageStats, as: StorageStats.self)
    }

    public func compactStorage(reextractSmartData: Bool) async throws -> CompactStorageResult {
        try await invoke(.compactStorage(reextractSmartData: reextractSmartData), as: CompactStorageResult.self)
    }

    public func pollEvents(maxEvents: UInt32) async throws -> [CoreEvent] {
        let box = self.handleBox
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            eventWaitQueue.async {
                do {
                    let eventData = try box.pollEvents(maxEvents: maxEvents)
                    continuation.resume(returning: eventData)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        do {
            return try CoreJSON.makeDecoder().decode([CoreEvent].self, from: data)
        } catch {
            throw CoreClientError.decodingFailed(error.localizedDescription)
        }
    }

    public func waitEvents(maxEvents: UInt32, timeoutMs: UInt32) async throws -> [CoreEvent] {
        let box = self.handleBox
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            eventWaitQueue.async {
                do {
                    let eventData = try box.waitEvents(maxEvents: maxEvents, timeoutMs: timeoutMs)
                    continuation.resume(returning: eventData)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        do {
            return try CoreJSON.makeDecoder().decode([CoreEvent].self, from: data)
        } catch {
            throw CoreClientError.decodingFailed(error.localizedDescription)
        }
    }

    public func eventStream(pollIntervalNanoseconds: UInt64 = 5_000_000_000) -> AsyncStream<CoreEvent> {
        let timeoutMs = UInt32(max(250, min(pollIntervalNanoseconds / 1_000_000, 10_000)))
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    if let events = try? await self.waitEvents(maxEvents: 64, timeoutMs: timeoutMs) {
                        for event in events {
                            continuation.yield(event)
                        }
                    } else {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }

    public func eventBatchStream(pollIntervalNanoseconds: UInt64 = 5_000_000_000) -> AsyncStream<[CoreEvent]> {
        let timeoutMs = UInt32(max(250, min(pollIntervalNanoseconds / 1_000_000, 10_000)))
        return AsyncStream { continuation in
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    if let events = try? await self.waitEvents(maxEvents: 64, timeoutMs: timeoutMs) {
                        if !events.isEmpty {
                            continuation.yield(events)
                        }
                    } else {
                        try? await Task.sleep(nanoseconds: 250_000_000)
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in
                task.cancel()
            }
        }
    }
}
