import Foundation
import Observation

public struct ComposeDraft: Codable, Equatable, Sendable {
    public var accountId: String
    public var toText: String
    public var ccText: String
    public var subject: String
    public var bodyText: String
    public var attachments: [ComposeAttachment]
    public var updatedAt: Date

    public init(
        accountId: String = "",
        toText: String = "",
        ccText: String = "",
        subject: String = "",
        bodyText: String = "",
        attachments: [ComposeAttachment] = [],
        updatedAt: Date = Date()
    ) {
        self.accountId = accountId
        self.toText = toText
        self.ccText = ccText
        self.subject = subject
        self.bodyText = bodyText
        self.attachments = attachments
        self.updatedAt = updatedAt
    }
}

public protocol DraftStorageProtocol: Sendable {
    func saveDraft(_ draft: ComposeDraft) async
    func loadDraft() async -> ComposeDraft?
    func clearDraft() async
}

public actor InMemoryDraftStorage: DraftStorageProtocol {
    private var stored: ComposeDraft?
    public init() {}
    public func saveDraft(_ draft: ComposeDraft) async { stored = draft }
    public func loadDraft() async -> ComposeDraft? { stored }
    public func clearDraft() async { stored = nil }
}

public actor FileDraftStorage: DraftStorageProtocol {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func saveDraft(_ draft: ComposeDraft) async {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? CoreJSON.makeEncoder().encode(draft) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    public func loadDraft() async -> ComposeDraft? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        return try? CoreJSON.makeDecoder().decode(ComposeDraft.self, from: data)
    }

    public func clearDraft() async {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

@MainActor
@Observable
public final class ComposeViewModel {
    public var isPresented: Bool = false
    public var availableAccounts: [AccountConfig] = []
    public var selectedAccountId: String = ""
    public var toText: String = ""
    public var ccText: String = ""
    public var bccText: String = ""
    public var showBccField: Bool = false
    public var subject: String = ""
    public var bodyText: String = ""
    public var attachments: [ComposeAttachment] = []
    public var inReplyTo: String?
    public var references: [String] = []
    public var isDraftDirty: Bool = false
    public var lastDraftSavedAt: Date?
    public var isPendingUndoSend: Bool = false
    public var undoRemainingSeconds: Int = 0
    public var didDispatchSend: Bool = false
    public var errorMessage: String?

    private let coreClient: any CoreClientProtocol
    private let draftStorage: any DraftStorageProtocol
    private let preferences: ReadingAndComposePreferences
    private let undoDelaySeconds: Int
    private let tickNanoseconds: UInt64
    private var undoTask: Task<Void, Never>?

    public init(
        coreClient: any CoreClientProtocol,
        draftStorage: any DraftStorageProtocol = InMemoryDraftStorage(),
        preferences: ReadingAndComposePreferences = .shared,
        undoDelaySeconds: Int = 5,
        tickNanoseconds: UInt64 = 1_000_000_000
    ) {
        self.coreClient = coreClient
        self.draftStorage = draftStorage
        self.preferences = preferences
        self.undoDelaySeconds = undoDelaySeconds
        self.tickNanoseconds = tickNanoseconds
    }

    public func open(accounts: [AccountConfig]) {
        undoTask?.cancel()
        availableAccounts = accounts
        if !accounts.contains(where: { $0.id == selectedAccountId }) {
            selectedAccountId = accounts.first?.id ?? ""
        }
        toText = ""
        ccText = ""
        bccText = ""
        showBccField = false
        subject = ""
        bodyText = preferences.formattedSignatureSuffix() ?? ""
        attachments = []
        inReplyTo = nil
        references = []
        isDraftDirty = false
        isPendingUndoSend = false
        undoRemainingSeconds = 0
        didDispatchSend = false
        errorMessage = nil
        isPresented = true
    }

    public func openPrefilled(
        accounts: [AccountConfig],
        to: String,
        cc: String = "",
        bcc: String = "",
        subject: String = "",
        body: String = ""
    ) {
        open(accounts: accounts)
        toText = to
        ccText = cc
        bccText = bcc
        showBccField = !bcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.subject = subject
        let sig = preferences.formattedSignatureSuffix() ?? ""
        if body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            bodyText = sig
        } else {
            bodyText = body + sig
        }
        isDraftDirty = !to.isEmpty || !subject.isEmpty || !body.isEmpty
    }

    public func openRestoringDraft(accounts: [AccountConfig]) async {
        open(accounts: accounts)
        if let saved = await draftStorage.loadDraft(),
           (!saved.toText.isEmpty || !saved.ccText.isEmpty || !saved.subject.isEmpty || !saved.bodyText.isEmpty || !saved.attachments.isEmpty) {
            if accounts.contains(where: { $0.id == saved.accountId }) {
                selectedAccountId = saved.accountId
            }
            toText = saved.toText
            ccText = saved.ccText
            subject = saved.subject
            bodyText = saved.bodyText
            attachments = saved.attachments
            lastDraftSavedAt = saved.updatedAt
            isDraftDirty = false
        }
    }

    public func closeAndPreserveDraftIfNeeded() {
        isPresented = false
        let hasContent = !toText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !ccText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !attachments.isEmpty
        if isDraftDirty && hasContent && !isPendingUndoSend {
            Task { await saveDraftNow() }
        }
    }

    public func openReply(to original: MessageDetail, accounts: [AccountConfig]) {
        open(accounts: accounts)
        if accounts.contains(where: { $0.id == original.summary.accountId }) {
            selectedAccountId = original.summary.accountId
        }
        let targetAddr = original.replyTo.first?.address ?? original.summary.from.address
        toText = targetAddr
        let origSubject = original.summary.subject
        subject = origSubject.lowercased().hasPrefix("re:") ? origSubject : "Re: \(origSubject)"
        inReplyTo = original.summary.messageIdHeader
        references = original.summary.messageIdHeader.map { [$0] } ?? []
        let bodySource = Self.quotedPlainText(from: original)
        let sig = preferences.formattedSignatureSuffix() ?? ""
        bodyText = "\(sig)\n\n---\nOn \(original.summary.receivedAt.formatted()), \(original.summary.from.address) wrote:\n\(bodySource)"
    }

    public func openReplyAll(to original: MessageDetail, accounts: [AccountConfig]) {
        openReply(to: original, accounts: accounts)
        let ownAddresses = Set(accounts.map { $0.email.lowercased() })
        let replyTargetLower = (original.replyTo.first?.address ?? original.summary.from.address).lowercased()
        let extra = (original.summary.to + original.cc)
            .map(\.address)
            .filter { addr in
                let lower = addr.lowercased()
                return lower != original.summary.from.address.lowercased()
                    && lower != replyTargetLower
                    && !ownAddresses.contains(lower)
            }
        var seen = Set<String>()
        let unique = extra.filter { seen.insert($0.lowercased()).inserted }
        ccText = unique.joined(separator: ", ")
    }

    public func openForward(original: MessageDetail, accounts: [AccountConfig]) {
        open(accounts: accounts)
        if accounts.contains(where: { $0.id == original.summary.accountId }) {
            selectedAccountId = original.summary.accountId
        }
        toText = ""
        let origSubject = original.summary.subject
        subject = origSubject.lowercased().hasPrefix("fwd:") ? origSubject : "Fwd: \(origSubject)"
        inReplyTo = nil
        references = []
        let bodySource = Self.quotedPlainText(from: original)
        let sig = preferences.formattedSignatureSuffix() ?? ""
        bodyText = "\(sig)\n\n--- Forwarded Message ---\nFrom: \(original.summary.from.address)\nSubject: \(origSubject)\n\n\(bodySource)"
    }

    private static func quotedPlainText(from detail: MessageDetail) -> String {
        if let text = detail.textBody, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return text
        }
        if let html = detail.sanitizedHtmlBody ?? detail.htmlBody,
           !html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let noStyle = html.replacingOccurrences(of: "(?is)<style\\b[^>]*>.*?</style>", with: "", options: .regularExpression)
            let withBreaks = noStyle.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>|</div>|</tr>|</li>", with: "\n", options: .regularExpression)
            let stripped = withBreaks.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                .replacingOccurrences(of: "&nbsp;", with: " ")
                .replacingOccurrences(of: "&amp;", with: "&")
                .replacingOccurrences(of: "&lt;", with: "<")
                .replacingOccurrences(of: "&gt;", with: ">")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !stripped.isEmpty {
                return stripped
            }
        }
        return detail.summary.snippet
    }

    public func selectAccount(id: String) {
        selectedAccountId = id
        isDraftDirty = true
    }

    public func updateDraft(
        to: String? = nil,
        cc: String? = nil,
        bcc: String? = nil,
        subject: String? = nil,
        body: String? = nil
    ) {
        if let to { toText = to }
        if let cc { ccText = cc }
        if let bcc { bccText = bcc }
        if let subject { self.subject = subject }
        if let body { bodyText = body }
        isDraftDirty = true
    }

    public func insertSnippet(_ text: String) {
        let trimmed = bodyText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            bodyText = text + (preferences.formattedSignatureSuffix() ?? "")
        } else {
            bodyText = "\(text)\n\n\(bodyText)"
        }
        isDraftDirty = true
    }

    public func saveDraftNow() async {
        let now = Date()
        let draft = ComposeDraft(
            accountId: selectedAccountId,
            toText: toText,
            ccText: ccText,
            subject: subject,
            bodyText: bodyText,
            attachments: attachments,
            updatedAt: now
        )
        await draftStorage.saveDraft(draft)
        isDraftDirty = false
        lastDraftSavedAt = now
    }

    public func addAttachment(filename: String, contentType: String, data: Data) {
        let attachment = ComposeAttachment(
            filename: filename,
            contentType: contentType,
            dataBase64: data.base64EncodedString()
        )
        attachments.append(attachment)
        isDraftDirty = true
    }

    public func removeAttachment(at index: Int) {
        guard attachments.indices.contains(index) else { return }
        attachments.remove(at: index)
        isDraftDirty = true
    }

    public func validationError() -> String? {
        if selectedAccountId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请选择发件邮箱账号"
        }
        let recipients = parseAddresses(toText)
        if recipients.isEmpty || recipients.contains(where: { !EmailProviderDetector.isValidEmail($0.address) }) {
            return "请输入有效的收件人邮箱地址"
        }
        let ccRecipients = parseAddresses(ccText)
        if ccRecipients.contains(where: { !EmailProviderDetector.isValidEmail($0.address) }) {
            return "请输入有效的抄送邮箱地址"
        }
        let bccRecipients = parseAddresses(bccText)
        if bccRecipients.contains(where: { !EmailProviderDetector.isValidEmail($0.address) }) {
            return "请输入有效的密送邮箱地址"
        }
        return nil
    }

    public func buildValidatedComposeMessage() -> ComposeMessage? {
        if let err = validationError() {
            errorMessage = err
            return nil
        }
        errorMessage = nil
        return ComposeMessage(
            accountId: selectedAccountId,
            to: parseAddresses(toText),
            cc: parseAddresses(ccText),
            bcc: parseAddresses(bccText),
            subject: subject,
            textBody: bodyText,
            htmlBody: nil,
            inReplyTo: inReplyTo,
            references: references,
            attachments: attachments
        )
    }

    public func clearAfterScheduling() async {
        isDraftDirty = false
        isPresented = false
        await draftStorage.clearDraft()
    }

    public func queueSend(
        credentialsProvider: @escaping @Sendable (String) async throws -> CredentialPayload
    ) {
        if let err = validationError() {
            errorMessage = err
            return
        }

        undoTask?.cancel()
        errorMessage = nil
        didDispatchSend = false
        isPendingUndoSend = true
        undoRemainingSeconds = undoDelaySeconds

        let accountId = selectedAccountId
        let accountProvider = availableAccounts.first(where: { $0.id == accountId })?.provider ?? .customImap
        let compose = ComposeMessage(
            accountId: accountId,
            to: parseAddresses(toText),
            cc: parseAddresses(ccText),
            bcc: parseAddresses(bccText),
            subject: subject,
            textBody: bodyText,
            htmlBody: nil,
            inReplyTo: inReplyTo,
            references: references,
            attachments: attachments
        )
        let ticks = undoDelaySeconds
        let interval = tickNanoseconds

        undoTask = Task { [weak self] in
            guard let self else { return }
            await self.saveDraftNow()
            for step in 0..<ticks {
                try? await Task.sleep(nanoseconds: interval)
                if Task.isCancelled { return }
                self.undoRemainingSeconds = max(0, ticks - step - 1)
            }
            if Task.isCancelled { return }

            do {
                let creds = try await credentialsProvider(accountId)
                try await self.coreClient.sendMessage(compose, credentials: creds, localRef: UUID().uuidString)
                self.isPendingUndoSend = false
                self.undoRemainingSeconds = 0
                self.didDispatchSend = true
                await self.draftStorage.clearDraft()
            } catch {
                self.isPendingUndoSend = false
                self.undoRemainingSeconds = 0
                self.errorMessage = FriendlyErrorTranslator.translate(error, provider: accountProvider).summary
                self.isPresented = true
            }
        }
    }

    public func cancelUndoSend() {
        undoTask?.cancel()
        undoTask = nil
        isPendingUndoSend = false
        undoRemainingSeconds = 0
    }

    private func parseAddresses(_ raw: String) -> [EmailAddress] {
        raw
            .split(whereSeparator: { $0 == "," || $0 == ";" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { token in
                if let lt = token.lastIndex(of: "<"),
                   let gt = token.lastIndex(of: ">"),
                   lt < gt {
                    let namePart = token[..<lt].trimmingCharacters(in: .whitespacesAndNewlines)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    let addrPart = token[token.index(after: lt)..<gt].trimmingCharacters(in: .whitespacesAndNewlines)
                    return EmailAddress(name: namePart.isEmpty ? nil : namePart, address: addrPart)
                }
                return EmailAddress(address: token)
            }
    }
}
