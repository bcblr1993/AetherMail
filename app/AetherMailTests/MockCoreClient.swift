import Foundation
@testable import AetherMail

enum SampleFixtures {
    static let now = Date(timeIntervalSince1970: 1_764_850_000)

    static let gmailAccount = AccountConfig(
        id: "acc-gmail",
        email: "alex@gmail.com",
        displayName: "Alex Gmail",
        provider: .gmail,
        authKind: .oauth2Pkce
    )

    static let qqAccount = AccountConfig(
        id: "acc-qq",
        email: "1029384@qq.com",
        displayName: "QQ 邮箱",
        provider: .qq,
        authKind: .appPassword
    )

    static let outlookAccount = AccountConfig(
        id: "acc-outlook",
        email: "alex.chen@outlook.com",
        displayName: "Outlook",
        provider: .outlook,
        authKind: .oauth2Pkce
    )

    static let allAccounts = [gmailAccount, qqAccount, outlookAccount]

    static let otpMessage = MessageSummary(
        id: "m1",
        accountId: "acc-gmail",
        folderId: "inbox-gmail",
        subject: "[GitHub] 登录验证码：849201",
        from: EmailAddress(name: "GitHub", address: "noreply@github.com"),
        to: [EmailAddress(address: "alex@gmail.com")],
        snippet: "您正在新的 Apple Silicon Mac 设备上登录 GitHub，本次验证码 10 分钟内有效。",
        receivedAt: now,
        isRead: false,
        isStarred: false,
        hasAttachments: false,
        category: .otp
    )

    static let billMessage = MessageSummary(
        id: "m2",
        accountId: "acc-qq",
        folderId: "inbox-qq",
        subject: "招商银行信用卡 2026年11月电子账单（应还 ¥4,280.50）",
        from: EmailAddress(name: "招商银行信用卡", address: "ccsvc@message.cmbchina.com"),
        to: [EmailAddress(address: "1029384@qq.com")],
        snippet: "尊敬的陈先生，您本期账单已生成，最后还款日 12月22日。附件含 PDF 明细账单。",
        receivedAt: now.addingTimeInterval(-600),
        isRead: false,
        isStarred: true,
        hasAttachments: true,
        category: .bill
    )

    static let logisticsMessage = MessageSummary(
        id: "m3",
        accountId: "acc-qq",
        folderId: "inbox-qq",
        subject: "您的快件已到达【上海徐汇营业点】，正在派送中",
        from: EmailAddress(name: "顺丰速运 SF Express", address: "notify@sf-express.com"),
        to: [EmailAddress(address: "1029384@qq.com")],
        snippet: "运单号 SF1429883102918，派件员张师傅正在为您派送。",
        receivedAt: now.addingTimeInterval(-1200),
        isRead: true,
        isStarred: false,
        hasAttachments: false,
        category: .logistics
    )

    static let appleDevMessage = MessageSummary(
        id: "m4",
        accountId: "acc-outlook",
        folderId: "inbox-outlook",
        subject: "Your macOS app notarization succeeded — AetherMail",
        from: EmailAddress(name: "Apple Developer", address: "developer@email.apple.com"),
        to: [EmailAddress(address: "alex.chen@outlook.com")],
        snippet: "Apple 公证服务已完成二进制安全扫描。",
        receivedAt: now.addingTimeInterval(-3600),
        isRead: true,
        isStarred: true,
        hasAttachments: true,
        category: .normal
    )

    static let allMessages = [otpMessage, billMessage, logisticsMessage, appleDevMessage]

    static let otpExtraction = ExtractionResult(
        id: "ext-1",
        messageId: "m1",
        accountId: "acc-gmail",
        kind: .otp,
        data: .otp(OtpExtraction(code: "849201", serviceName: "GitHub", expiresInSeconds: 600))
    )

    static let billExtraction = ExtractionResult(
        id: "ext-2",
        messageId: "m2",
        accountId: "acc-qq",
        kind: .bill,
        data: .bill(BillExtraction(amount: "4280.50", amountMinorUnits: 428050, currency: "CNY", merchant: "招商银行信用卡", dueDate: "2026-12-22"))
    )

    static let logisticsExtraction = ExtractionResult(
        id: "ext-3",
        messageId: "m3",
        accountId: "acc-qq",
        kind: .logistics,
        data: .logistics(LogisticsExtraction(trackingNumber: "SF1429883102918", carrier: "顺丰速运", status: "派送中"))
    )

    static let allExtractions = [otpExtraction, billExtraction, logisticsExtraction]

    static let sampleRules: [RuleDefinition] = [
        RuleDefinition(
            id: "r1",
            name: "验证码秒提 + 自动归档",
            enabled: true,
            priority: 1,
            condition: RuleConditionGroup(
                op: .and,
                predicates: [RulePredicate(field: .category, operatorKind: .equals, value: "otp")]
            ),
            actions: [.addLabel(label: "OTP"), .markRead]
        ),
        RuleDefinition(
            id: "r2",
            name: "银行账单归集",
            enabled: false,
            priority: 2,
            condition: RuleConditionGroup(
                op: .or,
                predicates: [RulePredicate(field: .subject, operatorKind: .contains, value: "账单")]
            ),
            actions: [.addLabel(label: "账单")]
        )
    ]
}

actor MockCoreClient: CoreClientProtocol {
    var accounts: [AccountConfig] = SampleFixtures.allAccounts
    var messages: [MessageSummary] = SampleFixtures.allMessages
    var detailsById: [String: MessageDetail] = [:]
    var extractions: [ExtractionResult] = SampleFixtures.allExtractions
    var rules: [RuleDefinition] = SampleFixtures.sampleRules

    private(set) var listMessagesCalls: [ListMessagesQuery] = []
    private(set) var archivedMessageIds: [[String]] = []
    private(set) var starredMutations: [(String, Bool)] = []
    private(set) var searchCalls: [SearchRequest] = []
    private(set) var savedRules: [RuleDefinition] = []
    private(set) var deletedRuleIds: [String] = []
    private(set) var backfillRequests: [BackfillRequest] = []
    private(set) var sentMessages: [(ComposeMessage, String)] = []

    var forcedError: Error?

    init() {
        for msg in SampleFixtures.allMessages {
            let ext = SampleFixtures.allExtractions.first { $0.messageId == msg.id }
            detailsById[msg.id] = MessageDetail(
                summary: msg,
                textBody: msg.snippet,
                htmlBody: "<p>\(msg.snippet)</p>",
                sanitizedHtmlBody: "<p>\(msg.snippet)</p>",
                rawBlake3Hash: "blake3-\(msg.id)",
                attachments: msg.hasAttachments ? [
                    AttachmentMeta(
                        id: "att-\(msg.id)",
                        messageId: msg.id,
                        filename: "statement.pdf",
                        contentType: "application/pdf",
                        sizeBytes: 1024,
                        blake3Hash: "att-hash-\(msg.id)"
                    )
                ] : [],
                extraction: ext
            )
        }
    }

    func setForcedError(_ error: Error?) {
        self.forcedError = error
    }

    func addIncomingMessage(_ message: MessageSummary, extraction: ExtractionResult? = nil) {
        messages.insert(message, at: 0)
        if let extraction {
            extractions.insert(extraction, at: 0)
        }
        detailsById[message.id] = MessageDetail(
            summary: message,
            textBody: message.snippet,
            extraction: extraction
        )
    }

    func ping() async throws -> PingResult {
        if let forcedError { throw forcedError }
        return PingResult(version: "0.1.0", protocolVersion: 1, timestamp: Date())
    }

    func listAccounts() async throws -> [AccountConfig] {
        if let forcedError { throw forcedError }
        return accounts
    }

    func upsertAccount(_ account: AccountConfig) async throws -> AccountConfig {
        if let forcedError { throw forcedError }
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
        } else {
            accounts.append(account)
        }
        return account
    }

    func deleteAccount(accountId: String) async throws {
        if let forcedError { throw forcedError }
        accounts.removeAll { $0.id == accountId }
    }

    func listFolders(accountId: String) async throws -> [Folder] {
        if let forcedError { throw forcedError }
        return [
            Folder(
                id: "inbox-\(accountId)",
                accountId: accountId,
                remoteId: "INBOX",
                name: "Inbox",
                role: .inbox,
                unreadCount: 1,
                totalCount: 10,
                uidValidity: 1,
                syncCursor: nil
            ),
            Folder(
                id: "trash-\(accountId)",
                accountId: accountId,
                remoteId: "TRASH",
                name: "Trash",
                role: .trash,
                unreadCount: 0,
                totalCount: 0,
                uidValidity: 1,
                syncCursor: nil
            )
        ]
    }

    func listMessages(_ query: ListMessagesQuery) async throws -> MessagePage {
        if let forcedError { throw forcedError }
        listMessagesCalls.append(query)
        let filtered = messages.filter { msg in
            if let acc = query.accountId, msg.accountId != acc { return false }
            if let cat = query.category, msg.category != cat { return false }
            if query.unreadOnly == true, msg.isRead { return false }
            if query.starredOnly == true, !msg.isStarred { return false }
            return true
        }
        return MessagePage(items: filtered, nextCursor: nil, totalEstimate: UInt64(filtered.count))
    }

    func getMessage(messageId: String) async throws -> MessageDetail {
        if let forcedError { throw forcedError }
        guard let detail = detailsById[messageId] else {
            throw CoreClientError.rpcError(RpcError(code: .notFound, message: "missing \(messageId)", retryable: false))
        }
        return detail
    }

    func mutateMessages(messageIds: [String], mutation: MessageMutation) async throws {
        if let forcedError { throw forcedError }
        for id in messageIds {
            if let idx = messages.firstIndex(where: { $0.id == id }) {
                switch mutation {
                case let .markRead(read):
                    messages[idx].isRead = read
                case let .markStarred(starred):
                    messages[idx].isStarred = starred
                case let .moveToFolder(folderId):
                    if folderId == "trash" {
                        messages[idx].folderId = "trash-\(messages[idx].accountId)"
                    } else {
                        messages.remove(at: idx)
                    }
                default:
                    break
                }
            }
        }
    }

    func toggleStar(messageId: String, starred: Bool) async throws {
        if let forcedError { throw forcedError }
        starredMutations.append((messageId, starred))
        if let idx = messages.firstIndex(where: { $0.id == messageId }) {
            messages[idx].isStarred = starred
        }
    }

    func archiveMessages(messageIds: [String], archiveFolderId: String?) async throws {
        if let forcedError { throw forcedError }
        archivedMessageIds.append(messageIds)
        messages.removeAll { messageIds.contains($0.id) }
    }

    func getAttachmentBytes(attachmentId: String) async throws -> AttachmentBytesResult {
        if let forcedError { throw forcedError }
        return AttachmentBytesResult(
            attachmentId: attachmentId,
            filename: "statement.pdf",
            contentType: "application/pdf",
            dataBase64: Data("PDF".utf8).base64EncodedString()
        )
    }

    func searchMessages(_ request: SearchRequest) async throws -> SearchResponse {
        if let forcedError { throw forcedError }
        searchCalls.append(request)
        let q = request.query.lowercased()
        let matched = messages.filter { msg in
            if q.isEmpty { return true }
            if q == "has:attachment" { return msg.hasAttachments }
            return msg.subject.lowercased().contains(q)
                || msg.snippet.lowercased().contains(q)
                || (msg.from.name?.lowercased().contains(q) ?? false)
        }
        let hits = matched.map { msg in
            SearchHit(
                message: msg,
                score: 1.0,
                highlightedSubject: "<mark>\(msg.subject)</mark>",
                highlightedSnippet: msg.snippet,
                matchedFields: ["subject"]
            )
        }
        return SearchResponse(
            hits: hits,
            totalHits: UInt64(hits.count),
            tookMs: 4,
            parsedQuery: ParsedSearchQuery(raw: request.query)
        )
    }

    func parseSearchQuery(_ query: String) async throws -> ParsedSearchQuery {
        if let forcedError { throw forcedError }
        return ParsedSearchQuery(raw: query)
    }

    func listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32) async throws -> [ExtractionResult] {
        if let forcedError { throw forcedError }
        return extractions.filter { item in
            if let accountId, item.accountId != accountId { return false }
            if let kind, item.kind != kind { return false }
            return true
        }
    }

    func listRules() async throws -> [RuleDefinition] {
        if let forcedError { throw forcedError }
        return rules
    }

    func saveRule(_ rule: RuleDefinition) async throws -> RuleDefinition {
        if let forcedError { throw forcedError }
        savedRules.append(rule)
        if let idx = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[idx] = rule
        } else {
            rules.append(rule)
        }
        return rule
    }

    func deleteRule(ruleId: String) async throws {
        if let forcedError { throw forcedError }
        deletedRuleIds.append(ruleId)
        rules.removeAll { $0.id == ruleId }
    }

    func runRuleBackfill(_ request: BackfillRequest) async throws -> BackfillResult {
        if let forcedError { throw forcedError }
        backfillRequests.append(request)
        return BackfillResult(
            ruleId: request.ruleId,
            scannedCount: 500,
            matchedCount: 42,
            modifiedCount: request.dryRun ? 0 : 42,
            dryRun: request.dryRun
        )
    }

    func syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool) async throws {
        if let forcedError { throw forcedError }
    }

    func sendMessage(_ message: ComposeMessage, credentials: CredentialPayload, localRef: String) async throws {
        if let forcedError { throw forcedError }
        sentMessages.append((message, localRef))
    }

    func beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?) async throws -> OAuth2BeginResult {
        if let forcedError { throw forcedError }
        return OAuth2BeginResult(authorizationUrl: "https://example.com/auth", state: "st", codeVerifier: "ver")
    }

    func completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?) async throws -> OAuth2TokenResult {
        if let forcedError { throw forcedError }
        return OAuth2TokenResult(accessToken: "tok", refreshToken: "ref", expiresAt: nil, scope: nil)
    }

    func getStorageStats() async throws -> StorageStats {
        if let forcedError { throw forcedError }
        return StorageStats(accountCount: 3, messageCount: 4, uniqueBlobCount: 2, logicalBlobBytes: 2048, physicalBlobBytes: 1024, sqliteBytes: 4096, walBytes: 512)
    }

    func pollEvents(maxEvents: UInt32) async throws -> [CoreEvent] {
        if let forcedError { throw forcedError }
        return []
    }

    nonisolated func eventStream(pollIntervalNanoseconds: UInt64) -> AsyncStream<CoreEvent> {
        AsyncStream { $0.finish() }
    }
}
