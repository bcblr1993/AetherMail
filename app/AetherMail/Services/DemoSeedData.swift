import Foundation

public enum DemoSeedData {
    public static let accounts: [AccountConfig] = [
        AccountConfig(
            id: "acc-gmail",
            email: "alex@gmail.com",
            displayName: "Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce
        ),
        AccountConfig(
            id: "acc-qq",
            email: "1029384@qq.com",
            displayName: "QQ 邮箱",
            provider: .qq,
            authKind: .appPassword
        ),
        AccountConfig(
            id: "acc-outlook",
            email: "alex.chen@outlook.com",
            displayName: "Outlook",
            provider: .outlook,
            authKind: .oauth2Pkce
        )
    ]

    public static func makeDemoMessages(now: Date = Date()) -> [MessageSummary] {
        [
            MessageSummary(
                id: "m1",
                accountId: "acc-gmail",
                folderId: "inbox-gmail",
                messageIdHeader: "<gh-otp-849201@github.com>",
                subject: "[GitHub] 登录验证码：849201",
                from: EmailAddress(name: "GitHub", address: "noreply@github.com"),
                to: [EmailAddress(address: "alex@gmail.com")],
                snippet: "您正在新的 Apple Silicon Mac 设备上登录 GitHub，本次验证码 10 分钟内有效。",
                receivedAt: now.addingTimeInterval(-90),
                isRead: false,
                isStarred: false,
                hasAttachments: false,
                category: .otp,
                trackingPixelsStripped: 1
            ),
            MessageSummary(
                id: "m2",
                accountId: "acc-qq",
                folderId: "inbox-qq",
                messageIdHeader: "<cmb-bill-202611@cmbchina.com>",
                subject: "招商银行信用卡 2026年11月电子账单（应还 ¥4,280.50）",
                from: EmailAddress(name: "招商银行信用卡", address: "ccsvc@message.cmbchina.com"),
                to: [EmailAddress(address: "1029384@qq.com")],
                snippet: "尊敬的陈先生，您本期账单已生成，最后还款日 12月22日。附件含 PDF 明细账单。",
                receivedAt: now.addingTimeInterval(-3600),
                isRead: false,
                isStarred: true,
                hasAttachments: true,
                category: .bill,
                labels: ["账单"],
                trackingPixelsStripped: 2
            ),
            MessageSummary(
                id: "m3",
                accountId: "acc-qq",
                folderId: "inbox-qq",
                messageIdHeader: "<sf-1429883102918@sf-express.com>",
                subject: "您的快件已到达【上海徐汇营业点】，正在派送中",
                from: EmailAddress(name: "顺丰速运 SF Express", address: "notify@sf-express.com"),
                to: [EmailAddress(address: "1029384@qq.com")],
                snippet: "运单号 SF1429883102918，派件员张师傅正在为您派送，预计今日 14:00 前送达。",
                receivedAt: now.addingTimeInterval(-7200),
                isRead: true,
                isStarred: false,
                hasAttachments: false,
                category: .logistics,
                trackingPixelsStripped: 1
            ),
            MessageSummary(
                id: "m4",
                accountId: "acc-outlook",
                folderId: "inbox-outlook",
                messageIdHeader: "<notarize-ok@email.apple.com>",
                subject: "Your macOS app notarization succeeded — AetherMail",
                from: EmailAddress(name: "Apple Developer", address: "developer@email.apple.com"),
                to: [EmailAddress(address: "alex.chen@outlook.com")],
                snippet: "Apple 公证服务已完成二进制安全扫描，您的 Apple Silicon 应用包已签发公证票据。",
                receivedAt: now.addingTimeInterval(-86400),
                isRead: true,
                isStarred: true,
                hasAttachments: true,
                category: .normal,
                trackingPixelsStripped: 0
            ),
            MessageSummary(
                id: "m5",
                accountId: "acc-gmail",
                folderId: "inbox-gmail",
                messageIdHeader: "<apple-inv-w928371645@apple.com.cn>",
                subject: "您的增值税电子普通发票已开具（MacBook Pro 配件）",
                from: EmailAddress(name: "Apple Store 电子发票", address: "invoice@apple.com.cn"),
                to: [EmailAddress(address: "alex@gmail.com")],
                snippet: "订单号 W928371645 电子发票已开具，金额 ¥699.00，请下载附件保存。",
                receivedAt: now.addingTimeInterval(-95000),
                isRead: true,
                isStarred: false,
                hasAttachments: true,
                category: .bill,
                labels: ["发票"],
                trackingPixelsStripped: 1
            ),
            MessageSummary(
                id: "m6",
                accountId: "acc-outlook",
                folderId: "inbox-outlook",
                messageIdHeader: "<ms-otp-391048@microsoft.com>",
                subject: "Microsoft 账户安全代码：391048",
                from: EmailAddress(name: "Microsoft Account", address: "account-security-noreply@accountprotection.microsoft.com"),
                to: [EmailAddress(address: "alex.chen@outlook.com")],
                snippet: "请使用安全代码 391048 验证您的 Outlook OAuth2 设备授权。",
                receivedAt: now.addingTimeInterval(-172800),
                isRead: true,
                isStarred: false,
                hasAttachments: false,
                category: .otp,
                trackingPixelsStripped: 0
            ),
            MessageSummary(
                id: "m7",
                accountId: "acc-gmail",
                folderId: "inbox-gmail",
                messageIdHeader: "<weekly-digest-202612@swift.org>",
                subject: "Apple Silicon Weekly #42 · Swift 6 并发与长 HTML 周报排版测试",
                from: EmailAddress(name: "Apple Silicon Weekly", address: "digest@swift.org"),
                to: [EmailAddress(address: "alex@gmail.com")],
                snippet: "本期包含 40 项性能基准对比、完整响应式 HTML 表格与长图文技术通讯。",
                receivedAt: now.addingTimeInterval(-259200),
                isRead: true,
                isStarred: false,
                hasAttachments: false,
                category: .newsletter,
                trackingPixelsStripped: 1
            )
        ]
    }

    public static let extractions: [ExtractionResult] = [
        ExtractionResult(
            id: "ext-m1",
            messageId: "m1",
            accountId: "acc-gmail",
            kind: .otp,
            data: .otp(OtpExtraction(code: "849201", serviceName: "GitHub", expiresInSeconds: 600, purpose: "登录验证"))
        ),
        ExtractionResult(
            id: "ext-m2",
            messageId: "m2",
            accountId: "acc-qq",
            kind: .bill,
            data: .bill(BillExtraction(amount: "4280.50", amountMinorUnits: 428050, currency: "CNY", merchant: "招商银行信用卡", dueDate: "2026-12-22"))
        ),
        ExtractionResult(
            id: "ext-m3",
            messageId: "m3",
            accountId: "acc-qq",
            kind: .logistics,
            data: .logistics(LogisticsExtraction(trackingNumber: "SF1429883102918", carrier: "顺丰速运", status: "派送中 · 预计今日 14:00 前送达", estimatedDelivery: "今日 14:00"))
        ),
        ExtractionResult(
            id: "ext-m5",
            messageId: "m5",
            accountId: "acc-gmail",
            kind: .bill,
            data: .bill(BillExtraction(amount: "699.00", amountMinorUnits: 69900, currency: "CNY", merchant: "Apple Store 中国", dueDate: "2026-12-03", invoiceNumber: "W928371645"))
        ),
        ExtractionResult(
            id: "ext-m6",
            messageId: "m6",
            accountId: "acc-outlook",
            kind: .otp,
            data: .otp(OtpExtraction(code: "391048", serviceName: "Microsoft", expiresInSeconds: 300, purpose: "安全代码"))
        )
    ]

    public static let rules: [RuleDefinition] = [
        RuleDefinition(
            id: "r1",
            name: "验证码秒提 + 15 分钟自动归档",
            enabled: true,
            priority: 1,
            stopProcessing: false,
            condition: RuleConditionGroup(
                op: .and,
                predicates: [RulePredicate(field: .category, operatorKind: .equals, value: "otp")]
            ),
            actions: [.addLabel(label: "验证码"), .moveToFolder(folderRole: .archive, folderName: "Archive")]
        ),
        RuleDefinition(
            id: "r2",
            name: "银行账单与电子发票自动归集",
            enabled: true,
            priority: 2,
            stopProcessing: false,
            condition: RuleConditionGroup(
                op: .or,
                predicates: [
                    RulePredicate(field: .subject, operatorKind: .contains, value: "账单"),
                    RulePredicate(field: .subject, operatorKind: .contains, value: "发票")
                ]
            ),
            actions: [.addLabel(label: "账单"), .setCategory(category: .bill)]
        ),
        RuleDefinition(
            id: "r3",
            name: "顺丰 / 京东 / 菜鸟物流自动追踪",
            enabled: true,
            priority: 3,
            stopProcessing: false,
            condition: RuleConditionGroup(
                op: .and,
                predicates: [RulePredicate(field: .category, operatorKind: .equals, value: "logistics")]
            ),
            actions: [.setCategory(category: .logistics), .addLabel(label: "物流")]
        ),
        RuleDefinition(
            id: "r4",
            name: "营销推广与订阅简报静默归档",
            enabled: true,
            priority: 4,
            stopProcessing: true,
            condition: RuleConditionGroup(
                op: .and,
                predicates: [RulePredicate(field: .header("List-Unsubscribe"), operatorKind: .isTrue, value: "true")]
            ),
            actions: [.markRead, .skipNotification]
        )
    ]

    public static func makeDetail(for msg: MessageSummary) -> MessageDetail {
        let ext = extractions.first { $0.messageId == msg.id }
        let htmlBody: String
        let attachments: [AttachmentMeta]
        switch msg.id {
        case "m1":
            htmlBody = """
            <p>你好 Alex，</p>
            <p>我们检测到一次来自 <strong>macOS (Apple Silicon)</strong> 的登录请求。请在页面中输入以下 6 位安全验证码以继续：</p>
            <p style="font-size:20px;font-weight:bold;letter-spacing:4px;">849201</p>
            <p>如果这不是你的操作，请立即修改密码并检查 SSH 密钥。</p>
            <img src="https://open.track.example/pixel.gif" width="1" height="1" />
            """
            attachments = []
        case "m2":
            htmlBody = """
            <p>尊敬的陈先生：</p>
            <p>感谢您使用招商银行信用卡！您的 2026 年 11 月电子账单已生成：</p>
            <ul>
              <li>本期应还金额：<strong>¥4,280.50</strong></li>
              <li>最低还款额：¥428.05</li>
              <li>最后还款日：2026年12月22日</li>
            </ul>
            <p>详细消费记录与电子发票请查看附件 PDF，点击附件可直接调用 macOS QuickLook 预览。</p>
            """
            attachments = [
                AttachmentMeta(id: "att-m2", messageId: "m2", filename: "CMB_202611_电子账单.pdf", contentType: "application/pdf", sizeBytes: 438_272, blake3Hash: "cmb202611")
            ]
        case "m3":
            htmlBody = """
            <p>您好，您的顺丰特快包裹最新动态如下：</p>
            <ul>
              <li>快递单号：<code>SF1429883102918</code></li>
              <li>当前节点：上海徐汇桂林路营业点</li>
              <li>物流状态：派件员张师傅（138****9210）正在派送中</li>
            </ul>
            <p>请注意保持手机畅通，祝您生活愉快！</p>
            """
            attachments = []
        case "m4":
            htmlBody = """
            <p>Hello Developer,</p>
            <p>Your Mac software has been notarized. You can now export and distribute your <strong>arm64</strong> application to users on macOS.</p>
            <ul>
              <li>Bundle ID: com.aethermail.app</li>
              <li>Architecture: arm64 (Apple Silicon)</li>
              <li>Status: Accepted</li>
            </ul>
            """
            attachments = [
                AttachmentMeta(id: "att-m4", messageId: "m4", filename: "notarization-log.json", contentType: "application/json", sizeBytes: 18_432, blake3Hash: "notarize01")
            ]
        case "m5":
            htmlBody = """
            <p>感谢您在 Apple Store 购物！</p>
            <p>您的增值税电子普通发票已开具完成，发票文件附于本邮件中。</p>
            <ul>
              <li>订单编号：W928371645</li>
              <li>发票金额：<strong>¥699.00</strong></li>
              <li>开票日期：2026年12月03日</li>
            </ul>
            """
            attachments = [
                AttachmentMeta(id: "att-m5", messageId: "m5", filename: "Apple_电子发票_W928371645.pdf", contentType: "application/pdf", sizeBytes: 220_160, blake3Hash: "appleinv05")
            ]
        case "m7":
            let sections = (1...36).map { idx in
                """
                <div style="padding:12px 14px;margin-bottom:12px;border:1px solid rgba(128,128,128,0.2);border-radius:8px;">
                  <h3 style="margin:0 0 6px 0;">#\(idx) Swift 6 Strict Concurrency &amp; Rust FFI 零拷贝优化</h3>
                  <p style="margin:0;">第 \(idx) 节详细分析了 macOS 15 WKWebView 与 SwiftUI ScrollView 协同滚动、Zstd 本地去重归档以及 Tantivy 中文分词索引在 10 万封邮件规模下的实时响应表现。</p>
                </div>
                """
            }.joined(separator: "\n")
            htmlBody = """
            <!DOCTYPE html>
            <html>
            <head>
              <meta charset="utf-8" />
              <style>
                html, body { height: 100%; overflow: hidden; margin: 0; }
                .newsletter-shell { height: 100%; overflow: auto; }
              </style>
            </head>
            <body>
              <div class="newsletter-shell" style="height:100%;overflow:auto;">
                <h2>Apple Silicon Weekly #42</h2>
                <p>这是一封包含完整 DOCTYPE、全局 CSS 高度锁定以及宽表格的真实长图文周报，用于验证长邮件完整展开与顺滑滚动。</p>
                <table style="width:1280px;border-collapse:collapse;margin:12px 0;">
                  <tr>
                    <th style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">模块</th>
                    <th style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">100k 检索耗时</th>
                    <th style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">Zstd 压缩率</th>
                    <th style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">内存占用</th>
                    <th style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">备注说明</th>
                  </tr>
                  <tr>
                    <td style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">aethermail-search</td>
                    <td style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">2.8 ms</td>
                    <td style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">—</td>
                    <td style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">34 MB</td>
                    <td style="border:1px solid rgba(128,128,128,0.3);padding:6px 10px;">jieba-rs + Tantivy BM25 跨账号即时检索</td>
                  </tr>
                </table>
                \(sections)
                <p style="font-weight:bold;">— 周报底部结束标志 —</p>
              </div>
            </body>
            </html>
            """
            attachments = []
        default:
            htmlBody = "<p>\(msg.snippet)</p>"
            attachments = []
        }

        let headers: [HeaderPair] = msg.id == "m7"
            ? [
                HeaderPair(name: "List-Unsubscribe", value: "<https://swift.org/unsubscribe/weekly>, <mailto:unsubscribe@swift.org>"),
                HeaderPair(name: "List-Unsubscribe-Post", value: "List-Unsubscribe=One-Click")
            ]
            : []

        return MessageDetail(
            summary: msg,
            textBody: msg.snippet,
            htmlBody: htmlBody,
            sanitizedHtmlBody: nil,
            rawBlake3Hash: "demo-\(msg.id)",
            attachments: attachments,
            extraction: ext,
            headers: headers
        )
    }
}

public actor DemoCoreClient: CoreClientProtocol {
    private var accounts = DemoSeedData.accounts
    private var messages = DemoSeedData.makeDemoMessages()
    private var extractions = DemoSeedData.extractions
    private var rules = DemoSeedData.rules
    private var eventQueue: [CoreEvent] = []

    public init() {}

    public func simulateIncomingOtpMail() {
        let code = String(Int.random(in: 100000...999999))
        let id = "m-live-\(Int(Date().timeIntervalSince1970 * 1000))"
        let msg = MessageSummary(
            id: id,
            accountId: "acc-qq",
            folderId: "inbox-qq",
            subject: "【腾讯云】敏感操作验证码：\(code)",
            from: EmailAddress(name: "腾讯云安全中心", address: "security@cloud.tencent.com"),
            to: [EmailAddress(address: "1029384@qq.com")],
            snippet: "您正在执行控制台安全验证，验证码 \(code)，5 分钟内有效。",
            receivedAt: Date(),
            isRead: false,
            isStarred: false,
            hasAttachments: false,
            category: .otp,
            trackingPixelsStripped: 1
        )
        let ext = ExtractionResult(
            id: "ext-\(id)",
            messageId: id,
            accountId: "acc-qq",
            kind: .otp,
            data: .otp(OtpExtraction(code: code, serviceName: "腾讯云", expiresInSeconds: 300))
        )
        messages.insert(msg, at: 0)
        extractions.insert(ext, at: 0)
        eventQueue.append(.messagesChanged(accountId: "acc-qq", folderId: "inbox-qq", messageIds: [id]))
        eventQueue.append(.extractionDetected(messageId: id, extraction: ext))
    }

    public func ping() async throws -> PingResult {
        PingResult(version: "0.1.0-demo", protocolVersion: 1, timestamp: Date())
    }

    public func listAccounts() async throws -> [AccountConfig] { accounts }

    public func upsertAccount(_ account: AccountConfig) async throws -> AccountConfig {
        if let idx = accounts.firstIndex(where: { $0.id == account.id }) {
            accounts[idx] = account
        } else {
            accounts.append(account)
        }
        return account
    }

    public func deleteAccount(accountId: String) async throws {
        accounts.removeAll { $0.id == accountId }
    }

    public func listFolders(accountId: String) async throws -> [Folder] {
        [
            Folder(id: "inbox-\(accountId)", accountId: accountId, remoteId: "INBOX", name: "Inbox", role: .inbox, unreadCount: 2, totalCount: 6, uidValidity: 1, syncCursor: nil),
            Folder(id: "sent-\(accountId)", accountId: accountId, remoteId: "SENT", name: "已发送", role: .sent, unreadCount: 0, totalCount: 0, uidValidity: 1, syncCursor: nil),
            Folder(id: "archive-\(accountId)", accountId: accountId, remoteId: "ARCHIVE", name: "已归档", role: .archive, unreadCount: 0, totalCount: 0, uidValidity: 1, syncCursor: nil),
            Folder(id: "trash-\(accountId)", accountId: accountId, remoteId: "TRASH", name: "废纸篓", role: .trash, unreadCount: 0, totalCount: 0, uidValidity: 1, syncCursor: nil)
        ]
    }

    public func listMessages(_ query: ListMessagesQuery) async throws -> MessagePage {
        let filtered = messages.filter { msg in
            if let acc = query.accountId, msg.accountId != acc { return false }
            if let cat = query.category, msg.category != cat { return false }
            if query.unreadOnly == true, msg.isRead { return false }
            if query.starredOnly == true, !msg.isStarred { return false }
            return true
        }
        return MessagePage(items: filtered, nextCursor: nil, totalEstimate: UInt64(filtered.count))
    }

    public func listThreadMessages(threadId: String) async throws -> [MessageSummary] {
        messages
            .filter { $0.threadId == threadId }
            .sorted { $0.receivedAt < $1.receivedAt }
    }

    public func getMessage(messageId: String) async throws -> MessageDetail {
        guard let msg = messages.first(where: { $0.id == messageId }) else {
            throw CoreClientError.rpcError(RpcError(code: .notFound, message: "Message not found", retryable: false))
        }
        var detail = DemoSeedData.makeDetail(for: msg)
        if detail.extraction == nil {
            detail.extraction = extractions.first { $0.messageId == msg.id }
        }
        return detail
    }

    public func mutateMessages(messageIds: [String], mutation: MessageMutation) async throws {
        for id in messageIds {
            guard let idx = messages.firstIndex(where: { $0.id == id }) else { continue }
            let accId = messages[idx].accountId
            switch mutation {
            case let .markRead(read):
                messages[idx].isRead = read
            case let .markStarred(starred):
                messages[idx].isStarred = starred
            case let .moveToFolder(folderId):
                if folderId == "archive" {
                    messages[idx].folderId = "archive-\(accId)"
                } else if folderId == "trash" {
                    messages[idx].folderId = "trash-\(accId)"
                } else {
                    messages[idx].folderId = folderId
                }
            case let .delete(permanent):
                if permanent {
                    messages.remove(at: idx)
                } else {
                    messages[idx].folderId = "trash-\(accId)"
                }
            default:
                break
            }
        }
    }

    public func toggleStar(messageId: String, starred: Bool) async throws {
        try await mutateMessages(messageIds: [messageId], mutation: .markStarred(starred))
    }

    public func archiveMessages(messageIds: [String], archiveFolderId: String?) async throws {
        try await mutateMessages(messageIds: messageIds, mutation: .moveToFolder(folderId: archiveFolderId ?? "archive"))
    }

    public func getAttachmentBytes(attachmentId: String) async throws -> AttachmentBytesResult {
        AttachmentBytesResult(
            attachmentId: attachmentId,
            filename: "AetherMail_Preview.txt",
            contentType: "text/plain",
            dataBase64: Data("AetherMail Demo Attachment Content".utf8).base64EncodedString()
        )
    }

    public func searchMessages(_ request: SearchRequest) async throws -> SearchResponse {
        let q = request.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
                highlightedSubject: q.isEmpty ? msg.subject : msg.subject.replacingOccurrences(of: request.query, with: "<mark>\(request.query)</mark>", options: .caseInsensitive),
                highlightedSnippet: msg.snippet,
                matchedFields: ["subject", "snippet"]
            )
        }
        return SearchResponse(hits: hits, totalHits: UInt64(hits.count), tookMs: 3, parsedQuery: ParsedSearchQuery(raw: request.query))
    }

    public func parseSearchQuery(_ query: String) async throws -> ParsedSearchQuery {
        ParsedSearchQuery(raw: query)
    }

    public func listExtractions(accountId: String?, kind: ExtractionKind?, limit: UInt32, offset: UInt32) async throws -> [ExtractionResult] {
        extractions
    }

    public func listRules() async throws -> [RuleDefinition] { rules }

    public func saveRule(_ rule: RuleDefinition) async throws -> RuleDefinition {
        if let idx = rules.firstIndex(where: { $0.id == rule.id }) {
            rules[idx] = rule
        } else {
            rules.append(rule)
        }
        return rule
    }

    public func deleteRule(ruleId: String) async throws {
        rules.removeAll { $0.id == ruleId }
    }

    public func runRuleBackfill(_ request: BackfillRequest) async throws -> BackfillResult {
        BackfillResult(ruleId: request.ruleId, scannedCount: 284_612, matchedCount: 142, modifiedCount: request.dryRun ? 0 : 142, dryRun: request.dryRun)
    }

    public func syncAccount(accountId: String, credentials: CredentialPayload, fullSync: Bool) async throws {}

    public func sendMessage(_ message: ComposeMessage, credentials: CredentialPayload, localRef: String) async throws {
        let fromAddr = accounts.first(where: { $0.id == message.accountId })?.email ?? "me@aethermail.local"
        let sentId = "sent-\(localRef)"
        let summary = MessageSummary(
            id: sentId,
            accountId: message.accountId,
            folderId: "sent-\(message.accountId)",
            subject: message.subject,
            from: EmailAddress(name: "我", address: fromAddr),
            to: message.to,
            snippet: String((message.textBody ?? "").prefix(140)),
            receivedAt: Date(),
            isRead: true,
            isStarred: false,
            hasAttachments: !message.attachments.isEmpty,
            category: .normal
        )
        messages.insert(summary, at: 0)
        eventQueue.append(.messagesChanged(accountId: message.accountId, folderId: summary.folderId, messageIds: [sentId]))
        eventQueue.append(.sendCompleted(accountId: message.accountId, remoteId: sentId, localRef: localRef))
    }

    public func beginOAuth2Pkce(provider: ProviderKind, clientId: String, redirectUri: String, authUrlOverride: String?) async throws -> OAuth2BeginResult {
        OAuth2BeginResult(authorizationUrl: "https://accounts.google.com", state: "demo", codeVerifier: "demo")
    }

    public func completeOAuth2Pkce(provider: ProviderKind, clientId: String, code: String, codeVerifier: String, redirectUri: String, tokenUrlOverride: String?) async throws -> OAuth2TokenResult {
        OAuth2TokenResult(accessToken: "demo", refreshToken: nil, expiresAt: nil, scope: nil)
    }

    public func getStorageStats() async throws -> StorageStats {
        StorageStats(
            accountCount: UInt64(accounts.count),
            messageCount: 284_612,
            uniqueBlobCount: 198_420,
            logicalBlobBytes: 24_800_000_000,
            physicalBlobBytes: 14_200_000_000,
            sqliteBytes: 185_000_000,
            walBytes: 2_400_000
        )
    }

    public func pollEvents(maxEvents: UInt32) async throws -> [CoreEvent] {
        let count = min(Int(maxEvents), eventQueue.count)
        guard count > 0 else { return [] }
        let slice = Array(eventQueue.prefix(count))
        eventQueue.removeFirst(count)
        return slice
    }

    public nonisolated func eventStream(pollIntervalNanoseconds: UInt64 = 250_000_000) -> AsyncStream<CoreEvent> {
        AsyncStream { continuation in
            let task = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { break }
                    if let events = try? await self.pollEvents(maxEvents: 32) {
                        for ev in events {
                            continuation.yield(ev)
                        }
                    }
                    try? await Task.sleep(nanoseconds: pollIntervalNanoseconds)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
