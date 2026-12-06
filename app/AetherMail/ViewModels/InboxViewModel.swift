import Foundation
import Observation

@MainActor
@Observable
public final class InboxViewModel {
    public var selectedView: SidebarView = .unified
    public var quickFilter: QuickFilterChip = .all
    public var accounts: [AccountConfig] = []
    public var foldersByAccountId: [String: [Folder]] = [:]
    public var messages: [MessageSummary] = []
    public var nextCursor: PageCursor?
    public var selectedMessageId: String?
    public var selectedMessageDetail: MessageDetail?
    public var extractionsByMessageId: [String: ExtractionResult] = [:]
    public var storageStats: StorageStats?
    public var isLoading: Bool = false
    public var isSyncing: Bool = false
    public var isLoadingMore: Bool = false
    public var isBackfillingHistory: Bool = false
    public var isBackfillPaused: Bool = false
    public var backfillFetchedTotal: Int = 0
    public var backfillTotalHint: Int?
    public var hasMoreHistoryToBackfill: Bool = true
    public var errorMessage: String?
    public var toastMessage: String?

    private let coreClient: any CoreClientProtocol
    private var detailLoadTask: Task<Void, Never>?
    private var reloadDebounceTask: Task<Void, Never>?

    public init(coreClient: any CoreClientProtocol) {
        self.coreClient = coreClient
    }

    public var unreadTotalCount: Int {
        messages.filter { !$0.isRead && !isExcludedFromUnified($0) }.count
    }

    private func folderRole(for message: MessageSummary) -> FolderRole? {
        if let folders = foldersByAccountId[message.accountId],
           let match = folders.first(where: { $0.id == message.folderId }) {
            return match.role
        }
        let lower = message.folderId.lowercased()
        if lower.contains("sent") { return .sent }
        if lower.contains("archive") { return .archive }
        if lower.contains("trash") || lower.contains("deleted") { return .trash }
        if lower.contains("spam") || lower.contains("junk") { return .spam }
        if lower.contains("draft") { return .drafts }
        return nil
    }

    private func isExcludedFromUnified(_ message: MessageSummary) -> Bool {
        guard let role = folderRole(for: message) else { return false }
        return role == .sent || role == .archive || role == .trash || role == .spam || role == .drafts
    }

    public var filteredMessages: [MessageSummary] {
        messages.filter { msg in
            switch selectedView {
            case .unified, .rules:
                if isExcludedFromUnified(msg) { return false }
            case .starred:
                if !msg.isStarred || folderRole(for: msg) == .trash { return false }
            case .sent:
                if folderRole(for: msg) != .sent { return false }
            case .archive:
                if folderRole(for: msg) != .archive { return false }
            case .trash:
                if folderRole(for: msg) != .trash { return false }
            case .otp:
                if msg.category != .otp || isExcludedFromUnified(msg) { return false }
            case .bill:
                if msg.category != .bill || isExcludedFromUnified(msg) { return false }
            case .logistics:
                if msg.category != .logistics || isExcludedFromUnified(msg) { return false }
            case let .account(accountId):
                if msg.accountId != accountId || folderRole(for: msg) == .trash { return false }
            }

            switch quickFilter {
            case .all:
                return true
            case .unread:
                return !msg.isRead
            case .extracted:
                return extractionsByMessageId[msg.id] != nil
                    || msg.category == .otp
                    || msg.category == .bill
                    || msg.category == .logistics
            case .attachment:
                return msg.hasAttachments
            }
        }
    }

    public var unifiedCount: Int { messages.filter { !isExcludedFromUnified($0) }.count }
    public var starredCount: Int { messages.filter { $0.isStarred && folderRole(for: $0) != .trash }.count }
    public var sentCount: Int { messages.filter { folderRole(for: $0) == .sent }.count }
    public var archiveCount: Int { messages.filter { folderRole(for: $0) == .archive }.count }
    public var trashCount: Int { messages.filter { folderRole(for: $0) == .trash }.count }
    public var otpCount: Int { messages.filter { $0.category == .otp && !isExcludedFromUnified($0) }.count }
    public var inTransitLogisticsCount: Int { messages.filter { $0.category == .logistics && !isExcludedFromUnified($0) }.count }

    public var totalBillsFormatted: String {
        var totalsByCurrency: [String: Int64] = [:]
        for ext in extractionsByMessageId.values {
            if case let .bill(bill) = ext.data {
                let currency = bill.currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                let key = currency.isEmpty ? "CNY" : currency
                let minor: Int64
                if let m = bill.amountMinorUnits {
                    minor = m
                } else if let dec = Double(bill.amount) {
                    minor = Int64((dec * 100.0).rounded())
                } else {
                    minor = 0
                }
                if minor > 0 {
                    totalsByCurrency[key, default: 0] += minor
                }
            }
        }
        guard !totalsByCurrency.isEmpty else {
            return "¥0"
        }
        let preferredKey = totalsByCurrency["CNY"] != nil ? "CNY" : (totalsByCurrency.keys.sorted().first ?? "CNY")
        let cents = totalsByCurrency[preferredKey] ?? 0
        let symbol: String
        switch preferredKey {
        case "USD": symbol = "$"
        case "EUR": symbol = "€"
        case "GBP": symbol = "£"
        case "JPY": symbol = "¥"
        case "HKD": symbol = "HK$"
        default: symbol = preferredKey == "CNY" ? "¥" : "\(preferredKey) "
        }
        let amount = Double(cents) / 100.0
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let fractionDigits = (cents % 100 == 0) ? 0 : 2
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        return symbol + (formatter.string(from: NSNumber(value: amount)) ?? String(format: "%.2f", amount))
    }

    public func loadInitial(preservingError: Bool = false) async {
        isLoading = true
        defer { isLoading = false }
        if !preservingError {
            errorMessage = nil
        }

        do {
            async let accountsTask = coreClient.listAccounts()
            async let messagesTask = coreClient.listMessages(ListMessagesQuery(limit: 200))
            async let extractionsTask = coreClient.listExtractions(accountId: nil, kind: nil, limit: 200, offset: 0)

            let (loadedAccounts, page, loadedExtractions) = try await (accountsTask, messagesTask, extractionsTask)
            self.accounts = loadedAccounts
            await refreshFolders(for: loadedAccounts)
            self.messages = page.items.sorted { $0.receivedAt > $1.receivedAt }
            self.nextCursor = page.nextCursor

            var map: [String: ExtractionResult] = [:]
            for item in loadedExtractions {
                map[item.messageId] = item
            }
            self.extractionsByMessageId = map
            self.storageStats = try? await coreClient.getStorageStats()

            if let currentId = selectedMessageId,
               filteredMessages.contains(where: { $0.id == currentId }) {
                await loadDetail(for: currentId)
            } else if let firstId = filteredMessages.first?.id {
                selectedMessageId = firstId
                await loadDetail(for: firstId)
            } else {
                selectedMessageId = nil
                selectedMessageDetail = nil
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func loadMoreMessages() async {
        guard let cursor = nextCursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let page = try await coreClient.listMessages(ListMessagesQuery(cursor: cursor, limit: 200))
            self.nextCursor = page.nextCursor
            let existingIds = Set(messages.map(\.id))
            let additions = page.items.filter { !existingIds.contains($0.id) }
            if !additions.isEmpty {
                messages = (messages + additions).sorted { $0.receivedAt > $1.receivedAt }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func selectView(_ view: SidebarView) async {
        selectedView = view
        guard view != .rules else { return }
        if let currentId = selectedMessageId,
           filteredMessages.contains(where: { $0.id == currentId }) {
            await loadDetail(for: currentId)
        } else if let firstId = filteredMessages.first?.id {
            selectedMessageId = firstId
            await loadDetail(for: firstId)
        } else {
            selectedMessageId = nil
            selectedMessageDetail = nil
        }
    }

    public func setQuickFilter(_ filter: QuickFilterChip) {
        quickFilter = filter
        if let currentId = selectedMessageId,
           filteredMessages.contains(where: { $0.id == currentId }) {
            return
        }
        selectedMessageId = filteredMessages.first?.id
        if let id = selectedMessageId {
            scheduleDetailLoad(for: id)
        } else {
            selectedMessageDetail = nil
        }
    }

    public func selectMessage(id: String) async {
        selectedMessageId = id
        if let idx = messages.firstIndex(where: { $0.id == id }), !messages[idx].isRead {
            messages[idx].isRead = true
            try? await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(true))
        }
        await loadDetail(for: id)
    }

    public func moveSelectionNext() {
        let list = filteredMessages
        guard !list.isEmpty else { return }
        guard let currentId = selectedMessageId,
              let idx = list.firstIndex(where: { $0.id == currentId }) else {
            let firstId = list[0].id
            selectedMessageId = firstId
            markReadLocally(id: firstId)
            scheduleDetailLoad(for: firstId)
            return
        }
        let nextIdx = idx + 1
        guard nextIdx < list.count else { return }
        let nextId = list[nextIdx].id
        selectedMessageId = nextId
        markReadLocally(id: nextId)
        scheduleDetailLoad(for: nextId)
    }

    public func moveSelectionPrevious() {
        let list = filteredMessages
        guard !list.isEmpty else { return }
        guard let currentId = selectedMessageId,
              let idx = list.firstIndex(where: { $0.id == currentId }) else {
            let firstId = list[0].id
            selectedMessageId = firstId
            markReadLocally(id: firstId)
            scheduleDetailLoad(for: firstId)
            return
        }
        let prevIdx = idx - 1
        guard prevIdx >= 0 else { return }
        let prevId = list[prevIdx].id
        selectedMessageId = prevId
        markReadLocally(id: prevId)
        scheduleDetailLoad(for: prevId)
    }

    public func archiveSelected() async {
        guard let id = selectedMessageId else { return }
        let removedSubject = messages.first(where: { $0.id == id })?.subject ?? ""
        let listBefore = filteredMessages
        let removedIdx = listBefore.firstIndex(where: { $0.id == id })

        if let idx = messages.firstIndex(where: { $0.id == id }) {
            let accId = messages[idx].accountId
            if let archiveFolder = foldersByAccountId[accId]?.first(where: { $0.role == .archive }) {
                messages[idx].folderId = archiveFolder.id
            } else {
                messages.remove(at: idx)
            }
        }
        advanceSelectionAfterRemoval(removedIdx: removedIdx)

        do {
            try await coreClient.archiveMessages(messageIds: [id], archiveFolderId: nil)
            await refreshFolders(for: accounts)
            toastMessage = "已归档「\(String(removedSubject.prefix(18)))」"
        } catch {
            errorMessage = error.localizedDescription
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func moveSelectedToTrash() async {
        guard let id = selectedMessageId else { return }
        let removedSubject = messages.first(where: { $0.id == id })?.subject ?? ""
        let listBefore = filteredMessages
        let removedIdx = listBefore.firstIndex(where: { $0.id == id })
        let inTrashAlready = messages.first(where: { $0.id == id }).flatMap { folderRole(for: $0) } == .trash

        if let idx = messages.firstIndex(where: { $0.id == id }) {
            let accId = messages[idx].accountId
            if !inTrashAlready, let trashFolder = foldersByAccountId[accId]?.first(where: { $0.role == .trash }) {
                messages[idx].folderId = trashFolder.id
            } else {
                messages.remove(at: idx)
            }
        }
        advanceSelectionAfterRemoval(removedIdx: removedIdx)

        do {
            if inTrashAlready {
                try await coreClient.mutateMessages(messageIds: [id], mutation: .delete(permanent: true))
                toastMessage = "已彻底删除「\(String(removedSubject.prefix(18)))」"
            } else {
                try await coreClient.mutateMessages(messageIds: [id], mutation: .moveToFolder(folderId: "trash"))
                toastMessage = "已移入废纸篓「\(String(removedSubject.prefix(18)))」"
            }
            await refreshFolders(for: accounts)
        } catch {
            errorMessage = error.localizedDescription
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func toggleReadSelected() async {
        guard let id = selectedMessageId,
              let idx = messages.firstIndex(where: { $0.id == id }) else {
            return
        }
        let newState = !messages[idx].isRead
        messages[idx].isRead = newState
        if selectedMessageDetail?.summary.id == id {
            selectedMessageDetail?.summary.isRead = newState
        }
        do {
            try await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(newState))
            toastMessage = newState ? "已标为已读" : "已标为未读"
        } catch {
            if let revertIdx = messages.firstIndex(where: { $0.id == id }) {
                messages[revertIdx].isRead = !newState
            }
            errorMessage = error.localizedDescription
        }
    }

    public func toggleStarSelected() async {
        guard let id = selectedMessageId,
              let idx = messages.firstIndex(where: { $0.id == id }) else {
            return
        }
        let newState = !messages[idx].isStarred
        messages[idx].isStarred = newState
        if selectedMessageDetail?.summary.id == id {
            selectedMessageDetail?.summary.isStarred = newState
        }

        do {
            try await coreClient.toggleStar(messageId: id, starred: newState)
            toastMessage = newState ? "已加入星标重要" : "已取消星标"
        } catch {
            if let revertIdx = messages.firstIndex(where: { $0.id == id }) {
                messages[revertIdx].isStarred = !newState
            }
            errorMessage = error.localizedDescription
        }
    }

    public func renameAccount(id: String, newName: String) async {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var target = accounts.first(where: { $0.id == id }) else {
            return
        }
        target.displayName = trimmed
        target.updatedAt = Date()
        do {
            let saved = try await coreClient.upsertAccount(target)
            if let idx = accounts.firstIndex(where: { $0.id == id }) {
                accounts[idx] = saved
            }
            toastMessage = "已重命名为「\(trimmed)」"
        } catch {
            errorMessage = "重命名失败：\(error.localizedDescription)"
        }
    }

    public func deleteAccount(id: String, keychainStore: any KeychainStoreProtocol) async {
        do {
            try await coreClient.deleteAccount(accountId: id)
            try? keychainStore.deleteCredential(accountId: id)
            if case let .account(selectedId) = selectedView, selectedId == id {
                selectedView = .unified
            }
            await loadInitial()
            toastMessage = "已移除邮箱账号及其本地缓存"
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func syncAllAccounts(keychainStore: any KeychainStoreProtocol, fullSync: Bool = false) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        var syncedCount = 0
        var lastError: String?
        for acc in accounts where acc.syncEnabled {
            let creds: CredentialPayload?
            if acc.authKind == .oauth2Pkce, let tokens = try? keychainStore.loadOAuthTokens(accountId: acc.id) {
                creds = .oauth2(
                    accessToken: tokens.accessToken,
                    refreshToken: tokens.refreshToken,
                    expiresAt: tokens.expiresAt,
                    scope: tokens.scope
                )
            } else if let pwd = try? keychainStore.loadPassword(accountId: acc.id) {
                creds = .password(username: acc.email, secret: pwd)
            } else {
                creds = nil
            }
            guard let creds else {
                lastError = "账号 \(acc.email) 缺少钥匙串凭据，请重新接入"
                continue
            }
            do {
                try await coreClient.syncAccount(accountId: acc.id, credentials: creds, fullSync: fullSync)
                syncedCount += 1
            } catch {
                lastError = "\(acc.email) 同步失败：\(error.localizedDescription)"
            }
        }
        await loadInitial(preservingError: lastError != nil)
        if let lastError {
            errorMessage = lastError
        } else {
            errorMessage = nil
        }
        if syncedCount > 0 {
            toastMessage = "已完成 \(syncedCount) 个邮箱同步"
        }
    }

    public func handleCoreEvent(_ event: CoreEvent) async {
        switch event {
        case .messagesChanged:
            do {
                let page = try await coreClient.listMessages(ListMessagesQuery(limit: 200))
                await refreshFolders(for: accounts)
                self.messages = page.items.sorted { $0.receivedAt > $1.receivedAt }
                self.nextCursor = page.nextCursor
                let loadedExtractions = try await coreClient.listExtractions(accountId: nil, kind: nil, limit: 200, offset: 0)
                for ext in loadedExtractions {
                    self.extractionsByMessageId[ext.messageId] = ext
                }
                self.storageStats = try? await coreClient.getStorageStats()
            } catch {
                errorMessage = error.localizedDescription
            }

        case let .extractionDetected(messageId, extraction):
            extractionsByMessageId[messageId] = extraction
            if let idx = messages.firstIndex(where: { $0.id == messageId }) {
                switch extraction.kind {
                case .otp: messages[idx].category = .otp
                case .bill: messages[idx].category = .bill
                case .logistics: messages[idx].category = .logistics
                }
            }
            if selectedMessageDetail?.summary.id == messageId {
                selectedMessageDetail?.extraction = extraction
            }

        case .syncCompleted:
            reloadDebounceTask?.cancel()
            reloadDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.loadInitial(preservingError: true)
            }

        case let .syncProgress(_, _, fetched, totalHint, phase):
            if phase == .bodiesBackfill {
                backfillFetchedTotal = max(backfillFetchedTotal, Int(fetched))
                if let totalHint {
                    backfillTotalHint = Int(totalHint)
                }
            }

        case let .syncFailed(_, error, authExpired):
            errorMessage = authExpired ? "账号授权已过期，请重新登录：\(error)" : error

        default:
            break
        }
    }

    private func refreshFolders(for accounts: [AccountConfig]) async {
        var next: [String: [Folder]] = [:]
        for acc in accounts {
            if let list = try? await coreClient.listFolders(accountId: acc.id) {
                next[acc.id] = list
            }
        }
        self.foldersByAccountId = next
    }

    private func advanceSelectionAfterRemoval(removedIdx: Int?) {
        let listAfter = filteredMessages
        if let removedIdx, !listAfter.isEmpty {
            let nextIdx = min(removedIdx, listAfter.count - 1)
            selectedMessageId = listAfter[nextIdx].id
        } else {
            selectedMessageId = listAfter.first?.id
        }
    }

    private func reloadCurrentDetailAfterListChange() async {
        if let nextId = selectedMessageId {
            await loadDetail(for: nextId)
        } else {
            selectedMessageDetail = nil
        }
    }

    private func markReadLocally(id: String) {
        if let idx = messages.firstIndex(where: { $0.id == id }), !messages[idx].isRead {
            messages[idx].isRead = true
            Task { [coreClient] in
                try? await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(true))
            }
        }
    }

    private func scheduleDetailLoad(for id: String) {
        detailLoadTask?.cancel()
        detailLoadTask = Task { [weak self] in
            guard let self else { return }
            await self.loadDetail(for: id)
        }
    }

    private func loadDetail(for id: String) async {
        do {
            let detail = try await coreClient.getMessage(messageId: id)
            guard !Task.isCancelled, selectedMessageId == id else { return }
            var merged = detail
            if merged.extraction == nil, let ext = extractionsByMessageId[id] {
                merged.extraction = ext
            }
            selectedMessageDetail = merged
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }
}
