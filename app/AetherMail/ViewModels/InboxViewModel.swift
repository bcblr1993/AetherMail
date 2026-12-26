import Foundation
import Observation

public struct UndoableMailAction: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let messageId: String
        public let originalFolderId: String
        public let snapshot: MessageSummary
    }

    public let id: UUID
    public let summary: String
    public let entries: [Entry]

    public init(id: UUID = UUID(), summary: String, entries: [Entry]) {
        self.id = id
        self.summary = summary
        self.entries = entries
    }
}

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
    public var selectedMessageIds: Set<String> = []
    public var selectedMessageDetail: MessageDetail?
    public var selectedThreadMessages: [MessageSummary] = []
    public var pendingUndoAction: UndoableMailAction?
    public var snoozedEntriesById: [String: SnoozeEntry] = [:]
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
    private let snoozeStore: SnoozeStore
    private var detailLoadTask: Task<Void, Never>?
    private var reloadDebounceTask: Task<Void, Never>?
    private var cursorsByView: [SidebarView: PageCursor] = [:]
    private var serverViewCounts: [SidebarView: Int] = [:]
    private var serverUnreadCount: Int?
    private var hasHandledMessagesChangedInCycle = false
    @ObservationIgnored private lazy var fallbackScheduler = BackgroundSyncScheduler(
        userDefaults: UserDefaults(suiteName: "com.aethermail.inbox-fallback") ?? .standard
    )

    public init(coreClient: any CoreClientProtocol, snoozeStore: SnoozeStore = SnoozeStore()) {
        self.coreClient = coreClient
        self.snoozeStore = snoozeStore
        self.snoozedEntriesById = Dictionary(uniqueKeysWithValues: snoozeStore.allEntries().map { ($0.messageId, $0) })
    }

    public var unreadTotalCount: Int {
        if let serverUnreadCount, nextCursor != nil || messages.count >= 200 {
            return serverUnreadCount
        }
        return messages.filter { !$0.isRead && !isExcludedFromUnified($0) }.count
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
            case .snoozed:
                if snoozedEntriesById[msg.id] == nil { return false }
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
                let role = folderRole(for: msg)
                if msg.accountId != accountId || role == .trash || role == .spam || role == .drafts { return false }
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

    public var unifiedCount: Int {
        if let count = serverViewCounts[.unified], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { !isExcludedFromUnified($0) }.count
    }
    public var starredCount: Int {
        if let count = serverViewCounts[.starred], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { $0.isStarred && folderRole(for: $0) != .trash }.count
    }
    public var snoozedCount: Int {
        snoozedEntriesById.count
    }
    public var sentCount: Int {
        if let count = serverViewCounts[.sent], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { folderRole(for: $0) == .sent }.count
    }
    public var archiveCount: Int {
        if let count = serverViewCounts[.archive], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { folderRole(for: $0) == .archive }.count
    }
    public var trashCount: Int {
        if let count = serverViewCounts[.trash], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { folderRole(for: $0) == .trash }.count
    }
    public var otpCount: Int {
        if let count = serverViewCounts[.otp], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { $0.category == .otp && !isExcludedFromUnified($0) }.count
    }
    public var billCount: Int {
        if let count = serverViewCounts[.bill], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { $0.category == .bill && !isExcludedFromUnified($0) }.count
    }
    public var inTransitLogisticsCount: Int {
        if let count = serverViewCounts[.logistics], nextCursor != nil || messages.count >= 200 {
            return count
        }
        return messages.filter { $0.category == .logistics && !isExcludedFromUnified($0) }.count
    }

    public var totalBillsFormatted: String {
        let excludedIds = Set(messages.filter {
            let role = folderRole(for: $0)
            return role == .trash || role == .spam
        }.map(\.id))
        var totalsByCurrency: [String: Int64] = [:]
        for ext in extractionsByMessageId.values {
            if excludedIds.contains(ext.messageId) { continue }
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

    private func queryForView(_ view: SidebarView, cursor: PageCursor? = nil, limit: UInt32 = 200) -> ListMessagesQuery {
        switch view {
        case .unified, .rules:
            return ListMessagesQuery(cursor: cursor, limit: limit)
        case .starred:
            return ListMessagesQuery(starredOnly: true, cursor: cursor, limit: limit)
        case .snoozed:
            return ListMessagesQuery(folderRole: .archive, cursor: cursor, limit: limit)
        case .sent:
            return ListMessagesQuery(folderRole: .sent, cursor: cursor, limit: limit)
        case .archive:
            return ListMessagesQuery(folderRole: .archive, cursor: cursor, limit: limit)
        case .trash:
            return ListMessagesQuery(folderRole: .trash, cursor: cursor, limit: limit)
        case .otp:
            return ListMessagesQuery(category: .otp, cursor: cursor, limit: limit)
        case .bill:
            return ListMessagesQuery(category: .bill, cursor: cursor, limit: limit)
        case .logistics:
            return ListMessagesQuery(category: .logistics, cursor: cursor, limit: limit)
        case let .account(accountId):
            return ListMessagesQuery(accountId: accountId, cursor: cursor, limit: limit)
        }
    }

    private func mergeMessages(_ incoming: [MessageSummary], replaceAll: Bool = false) {
        if replaceAll {
            messages = incoming.sorted { $0.receivedAt > $1.receivedAt }
            return
        }
        var byId: [String: MessageSummary] = [:]
        byId.reserveCapacity(messages.count + incoming.count)
        for msg in messages {
            byId[msg.id] = msg
        }
        for msg in incoming {
            byId[msg.id] = msg
        }
        messages = byId.values.sorted { $0.receivedAt > $1.receivedAt }
    }

    private func refreshAuxiliaryViewCounts() async {
        // Only query SQLite view counts when total messages exceed the initial 200-item page.
        guard nextCursor != nil || messages.count >= 200 else {
            serverViewCounts = [:]
            serverUnreadCount = nil
            return
        }
        let rolesToCheck: [(SidebarView, ListMessagesQuery)] = [
            (.unified, ListMessagesQuery(folderRole: .inbox, limit: 1)),
            (.starred, ListMessagesQuery(starredOnly: true, limit: 1)),
            (.sent, ListMessagesQuery(folderRole: .sent, limit: 1)),
            (.archive, ListMessagesQuery(folderRole: .archive, limit: 1)),
            (.trash, ListMessagesQuery(folderRole: .trash, limit: 1)),
            (.otp, ListMessagesQuery(category: .otp, limit: 1)),
            (.bill, ListMessagesQuery(category: .bill, limit: 1)),
            (.logistics, ListMessagesQuery(category: .logistics, limit: 1))
        ]
        var nextCounts: [SidebarView: Int] = [:]
        for (view, query) in rolesToCheck {
            if let page = try? await coreClient.listMessages(query), let est = page.totalEstimate {
                nextCounts[view] = Int(est)
            }
        }
        serverViewCounts = nextCounts
        if let unreadPage = try? await coreClient.listMessages(ListMessagesQuery(folderRole: .inbox, unreadOnly: true, limit: 1)),
           let est = unreadPage.totalEstimate {
            serverUnreadCount = Int(est)
        }
    }

    public func loadInitial(preservingError: Bool = false) async {
        isLoading = true
        defer { isLoading = false }
        if !preservingError {
            errorMessage = nil
        }

        do {
            let fetchLimit = UInt32(max(200, messages.count))
            async let accountsTask = coreClient.listAccounts()
            async let messagesTask = coreClient.listMessages(queryForView(selectedView, limit: fetchLimit))
            async let extractionsTask = coreClient.listExtractions(accountId: nil, kind: nil, limit: 1000, offset: 0)

            let (loadedAccounts, page, loadedExtractions) = try await (accountsTask, messagesTask, extractionsTask)
            self.accounts = loadedAccounts
            await refreshFolders(for: loadedAccounts)
            mergeMessages(page.items, replaceAll: selectedView == .unified || selectedView == .rules)
            cursorsByView[selectedView] = page.nextCursor
            self.nextCursor = page.nextCursor

            var map: [String: ExtractionResult] = [:]
            for item in loadedExtractions {
                map[item.messageId] = item
            }
            self.extractionsByMessageId = map
            self.storageStats = try? await coreClient.getStorageStats()
            await refreshAuxiliaryViewCounts()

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
            AppLogger.ui.error("loadInitial failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func loadMoreMessages() async {
        let cursor = cursorsByView[selectedView] ?? nextCursor
        guard let cursor, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }

        do {
            let page = try await coreClient.listMessages(queryForView(selectedView, cursor: cursor, limit: 200))
            cursorsByView[selectedView] = page.nextCursor
            self.nextCursor = page.nextCursor
            mergeMessages(page.items)
        } catch {
            AppLogger.ui.error("loadInitial failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func selectView(_ view: SidebarView) async {
        selectedView = view
        selectedMessageIds.removeAll()
        guard view != .rules else { return }
        if nextCursor != nil || messages.count >= 200 || view != .unified {
            if let page = try? await coreClient.listMessages(queryForView(view, limit: 200)) {
                mergeMessages(page.items)
                cursorsByView[view] = page.nextCursor
                nextCursor = page.nextCursor
            }
        }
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
        selectedMessageIds = [id]
        var shouldMarkRead = false
        if let idx = messages.firstIndex(where: { $0.id == id }), !messages[idx].isRead {
            messages[idx].isRead = true
            shouldMarkRead = true
            if let count = serverUnreadCount, count > 0, !isExcludedFromUnified(messages[idx]) {
                serverUnreadCount = count - 1
            }
        }
        if shouldMarkRead {
            async let markTask: Void = {
                try? await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(true))
            }()
            async let detailTask: Void = loadDetail(for: id)
            _ = await (markTask, detailTask)
        } else {
            await loadDetail(for: id)
        }
    }

    public func jumpToMessage(id: String) async {
        if selectedView == .rules {
            selectedView = .unified
        }
        do {
            let detail = try await coreClient.getMessage(messageId: id)
            var summary = detail.summary
            if !summary.isRead {
                summary.isRead = true
                try? await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(true))
            }
            mergeMessages([summary])
            if let role = folderRole(for: summary) {
                switch role {
                case .sent: selectedView = .sent
                case .archive: selectedView = .archive
                case .trash: selectedView = .trash
                default:
                    if case let .account(accId) = selectedView, accId != summary.accountId {
                        selectedView = .unified
                    } else if selectedView != .unified && !filteredMessages.contains(where: { $0.id == id }) {
                        selectedView = .unified
                    }
                }
            } else if !filteredMessages.contains(where: { $0.id == id }) {
                selectedView = .unified
            }
            if !filteredMessages.contains(where: { $0.id == id }) {
                quickFilter = .all
            }
            selectedMessageId = id
            var merged = detail
            merged.summary = summary
            if merged.extraction == nil, let ext = extractionsByMessageId[id] {
                merged.extraction = ext
            }
            selectedMessageDetail = merged
            if let tid = merged.summary.threadId, !tid.isEmpty {
                let threadItems = (try? await coreClient.listThreadMessages(threadId: tid)) ?? []
                if !Task.isCancelled && selectedMessageId == id {
                    selectedThreadMessages = threadItems
                }
            } else {
                selectedThreadMessages = []
            }
        } catch {
            AppLogger.ui.error("loadInitial failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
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

    public func toggleSelection(id: String) {
        if selectedMessageIds.contains(id) {
            selectedMessageIds.remove(id)
            if selectedMessageId == id {
                selectedMessageId = selectedMessageIds.first
                if let next = selectedMessageId {
                    scheduleDetailLoad(for: next)
                }
            }
        } else {
            if let current = selectedMessageId, selectedMessageIds.isEmpty {
                selectedMessageIds.insert(current)
            }
            selectedMessageIds.insert(id)
            selectedMessageId = id
            scheduleDetailLoad(for: id)
        }
    }

    public func selectRange(to targetId: String) {
        let list = filteredMessages
        guard let targetIdx = list.firstIndex(where: { $0.id == targetId }) else { return }
        let anchorIdx = selectedMessageId.flatMap { aid in list.firstIndex(where: { $0.id == aid }) } ?? targetIdx
        let lower = min(anchorIdx, targetIdx)
        let upper = max(anchorIdx, targetIdx)
        for idx in lower...upper {
            selectedMessageIds.insert(list[idx].id)
        }
        selectedMessageId = targetId
        scheduleDetailLoad(for: targetId)
    }

    public func selectAllFiltered() {
        let ids = filteredMessages.map(\.id)
        selectedMessageIds = Set(ids)
        if selectedMessageId == nil, let first = ids.first {
            selectedMessageId = first
            scheduleDetailLoad(for: first)
        }
    }

    public func clearMultiSelection() {
        if let current = selectedMessageId {
            selectedMessageIds = [current]
        } else {
            selectedMessageIds.removeAll()
        }
    }

    public var effectiveBatchSelectionIds: [String] {
        let filteredIds = Set(filteredMessages.map(\.id))
        let intersected = selectedMessageIds.filter { filteredIds.contains($0) }
        if !intersected.isEmpty {
            return Array(intersected)
        }
        if let single = selectedMessageId, filteredIds.contains(single) {
            return [single]
        }
        return []
    }

    public func batchSetRead(_ isRead: Bool) async {
        let ids = effectiveBatchSelectionIds
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        var deltaUnread = 0
        for idx in messages.indices where idSet.contains(messages[idx].id) {
            if messages[idx].isRead != isRead {
                messages[idx].isRead = isRead
                if !isExcludedFromUnified(messages[idx]) {
                    deltaUnread += isRead ? -1 : 1
                }
            }
        }
        if let cur = selectedMessageDetail, idSet.contains(cur.summary.id) {
            selectedMessageDetail?.summary.isRead = isRead
        }
        if let count = serverUnreadCount {
            serverUnreadCount = max(0, count + deltaUnread)
        }
        do {
            try await coreClient.mutateMessages(messageIds: ids, mutation: .markRead(isRead))
            toastMessage = "已将 \(ids.count) 封邮件标为\(isRead ? "已读" : "未读")"
            clearMultiSelection()
        } catch {
            await loadInitial(preservingError: false)
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func batchSetStarred(_ starred: Bool) async {
        let ids = effectiveBatchSelectionIds
        guard !ids.isEmpty else { return }
        let idSet = Set(ids)
        for idx in messages.indices where idSet.contains(messages[idx].id) {
            messages[idx].isStarred = starred
        }
        if let cur = selectedMessageDetail, idSet.contains(cur.summary.id) {
            selectedMessageDetail?.summary.isStarred = starred
        }
        do {
            try await coreClient.mutateMessages(messageIds: ids, mutation: .markStarred(starred))
            await refreshAuxiliaryViewCounts()
            toastMessage = starred ? "已星标 \(ids.count) 封邮件" : "已取消 \(ids.count) 封星标"
            clearMultiSelection()
        } catch {
            await loadInitial(preservingError: false)
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func batchArchiveSelected() async {
        let ids = effectiveBatchSelectionIds
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            await archiveMessage(id: ids[0])
            clearMultiSelection()
            return
        }
        let snapshotMessages = messages
        let snapshotSelectedId = selectedMessageId
        let idSet = Set(ids)
        var undoEntries: [UndoableMailAction.Entry] = []
        var groupedByArchiveFolder: [String: [String]] = [:]

        for idx in stride(from: messages.count - 1, through: 0, by: -1) where idSet.contains(messages[idx].id) {
            let orig = messages[idx]
            undoEntries.append(UndoableMailAction.Entry(messageId: orig.id, originalFolderId: orig.folderId, snapshot: orig))
            if let archiveFolder = foldersByAccountId[orig.accountId]?.first(where: { $0.role == .archive }) {
                messages[idx].folderId = archiveFolder.id
                groupedByArchiveFolder[archiveFolder.id, default: []].append(orig.id)
            } else {
                messages.remove(at: idx)
                groupedByArchiveFolder["archive", default: []].append(orig.id)
            }
        }
        selectedMessageIds.removeAll()
        selectedMessageId = filteredMessages.first?.id

        do {
            for (folderKey, groupIds) in groupedByArchiveFolder {
                let targetId: String? = folderKey == "archive" ? nil : folderKey
                try await coreClient.archiveMessages(messageIds: groupIds, archiveFolderId: targetId)
            }
            await refreshFolders(for: accounts)
            await refreshAuxiliaryViewCounts()
            let label = "已归档 \(ids.count) 封邮件"
            pendingUndoAction = UndoableMailAction(summary: label, entries: undoEntries)
            toastMessage = label
        } catch {
            messages = snapshotMessages
            selectedMessageId = snapshotSelectedId
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func batchTrashSelected() async {
        let ids = effectiveBatchSelectionIds
        guard !ids.isEmpty else { return }
        if ids.count == 1 {
            await moveMessageToTrash(id: ids[0])
            clearMultiSelection()
            return
        }
        let snapshotMessages = messages
        let snapshotSelectedId = selectedMessageId
        let idSet = Set(ids)
        let inTrashAlready = selectedView == .trash
        var undoEntries: [UndoableMailAction.Entry] = []
        var groupedByTrashFolder: [String: [String]] = [:]

        for idx in stride(from: messages.count - 1, through: 0, by: -1) where idSet.contains(messages[idx].id) {
            let orig = messages[idx]
            if !inTrashAlready {
                undoEntries.append(UndoableMailAction.Entry(messageId: orig.id, originalFolderId: orig.folderId, snapshot: orig))
            }
            if !inTrashAlready, let trashFolder = foldersByAccountId[orig.accountId]?.first(where: { $0.role == .trash }) {
                messages[idx].folderId = trashFolder.id
                groupedByTrashFolder[trashFolder.id, default: []].append(orig.id)
            } else {
                messages.remove(at: idx)
                groupedByTrashFolder["trash", default: []].append(orig.id)
            }
        }
        selectedMessageIds.removeAll()
        selectedMessageId = filteredMessages.first?.id

        do {
            if inTrashAlready {
                try await coreClient.mutateMessages(messageIds: ids, mutation: .delete(permanent: true))
                pendingUndoAction = nil
                toastMessage = "已彻底删除 \(ids.count) 封邮件"
            } else {
                for (folderKey, groupIds) in groupedByTrashFolder {
                    try await coreClient.mutateMessages(messageIds: groupIds, mutation: .moveToFolder(folderId: folderKey))
                }
                let label = "已移入废纸篓 \(ids.count) 封邮件"
                pendingUndoAction = UndoableMailAction(summary: label, entries: undoEntries)
                toastMessage = label
            }
            await refreshFolders(for: accounts)
            await refreshAuxiliaryViewCounts()
        } catch {
            messages = snapshotMessages
            selectedMessageId = snapshotSelectedId
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func markAllUnreadAsReadInCurrentView() async {
        let unreadIds = filteredMessages.filter { !$0.isRead }.map(\.id)
        guard !unreadIds.isEmpty else { return }
        selectedMessageIds = Set(unreadIds)
        await batchSetRead(true)
    }

    public func undoLastAction() async {
        guard let action = pendingUndoAction else { return }
        pendingUndoAction = nil
        var groupedByOrigFolder: [String: [String]] = [:]
        for entry in action.entries {
            groupedByOrigFolder[entry.originalFolderId, default: []].append(entry.messageId)
            if let idx = messages.firstIndex(where: { $0.id == entry.messageId }) {
                messages[idx].folderId = entry.originalFolderId
            } else {
                messages.append(entry.snapshot)
            }
        }
        messages.sort { $0.receivedAt > $1.receivedAt }
        if let firstRestored = action.entries.first?.messageId {
            selectedMessageId = firstRestored
            selectedMessageIds = [firstRestored]
        }

        do {
            for (origFolderId, ids) in groupedByOrigFolder {
                try await coreClient.mutateMessages(messageIds: ids, mutation: .moveToFolder(folderId: origFolderId))
            }
            await refreshFolders(for: accounts)
            await refreshAuxiliaryViewCounts()
            toastMessage = "已撤销操作"
            await reloadCurrentDetailAfterListChange()
        } catch {
            errorMessage = "撤销失败：\(FriendlyErrorTranslator.translate(error).summary)"
            await loadInitial(preservingError: true)
        }
    }

    public func snoozeMessage(id: String, until targetDate: Date) async {
        guard let orig = messages.first(where: { $0.id == id }) else { return }
        let entry = SnoozeEntry(
            messageId: orig.id,
            originalFolderId: orig.folderId,
            subject: orig.subject,
            remindAt: targetDate
        )
        snoozeStore.snooze(entry)
        snoozedEntriesById[orig.id] = entry

        let accId = orig.accountId
        let archiveFolderId = foldersByAccountId[accId]?.first(where: { $0.role == .archive })?.id
        if let idx = messages.firstIndex(where: { $0.id == id }) {
            if let archiveFolderId {
                messages[idx].folderId = archiveFolderId
            }
        }
        try? await coreClient.archiveMessages(messageIds: [id], archiveFolderId: archiveFolderId)
        await refreshFolders(for: accounts)
        await refreshAuxiliaryViewCounts()
        if selectedMessageId == id {
            selectedMessageId = filteredMessages.first?.id
            await reloadCurrentDetailAfterListChange()
        }
        toastMessage = "已设稍后提醒：\(targetDate.formatted(date: .abbreviated, time: .shortened))"
    }

    public func unsnoozeMessage(id: String) async {
        guard let entry = snoozeStore.remove(messageId: id) else { return }
        snoozedEntriesById.removeValue(forKey: id)
        try? await coreClient.mutateMessages(messageIds: [id], mutation: .moveToFolder(folderId: entry.originalFolderId))
        try? await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(false))
        if let idx = messages.firstIndex(where: { $0.id == id }) {
            messages[idx].folderId = entry.originalFolderId
            messages[idx].isRead = false
        }
        await refreshFolders(for: accounts)
        await refreshAuxiliaryViewCounts()
        toastMessage = "已恢复至收件箱"
    }

    public func processDueSnoozes(asOf now: Date = Date()) async -> [SnoozeEntry] {
        let due = snoozeStore.popDueEntries(asOf: now)
        guard !due.isEmpty else { return [] }
        for entry in due {
            snoozedEntriesById.removeValue(forKey: entry.messageId)
            try? await coreClient.mutateMessages(messageIds: [entry.messageId], mutation: .moveToFolder(folderId: entry.originalFolderId))
            try? await coreClient.mutateMessages(messageIds: [entry.messageId], mutation: .markRead(false))
            if let idx = messages.firstIndex(where: { $0.id == entry.messageId }) {
                messages[idx].folderId = entry.originalFolderId
                messages[idx].isRead = false
            }
        }
        await refreshFolders(for: accounts)
        await refreshAuxiliaryViewCounts()
        toastMessage = "有 \(due.count) 封稍后提醒邮件已回到收件箱"
        return due
    }

    public func archiveSelected() async {
        if selectedMessageIds.count > 1 {
            await batchArchiveSelected()
            return
        }
        guard let id = selectedMessageId else { return }
        await archiveMessage(id: id)
    }

    public func archiveMessage(id: String) async {
        let snapshotMessages = messages
        let snapshotSelectedId = selectedMessageId
        let origSummary = messages.first(where: { $0.id == id })
        let removedSubject = origSummary?.subject ?? ""
        let listBefore = filteredMessages
        let removedIdx = listBefore.firstIndex(where: { $0.id == id })
        var targetArchiveFolderId: String?

        if let idx = messages.firstIndex(where: { $0.id == id }) {
            let accId = messages[idx].accountId
            if let archiveFolder = foldersByAccountId[accId]?.first(where: { $0.role == .archive }) {
                messages[idx].folderId = archiveFolder.id
                targetArchiveFolderId = archiveFolder.id
            } else {
                messages.remove(at: idx)
            }
        }
        if selectedMessageId == id {
            advanceSelectionAfterRemoval(removedIdx: removedIdx)
        }

        do {
            try await coreClient.archiveMessages(messageIds: [id], archiveFolderId: targetArchiveFolderId)
            await refreshFolders(for: accounts)
            await refreshAuxiliaryViewCounts()
            let msg = "已归档「\(String(removedSubject.prefix(18)))」"
            if let origSummary {
                pendingUndoAction = UndoableMailAction(
                    summary: msg,
                    entries: [UndoableMailAction.Entry(messageId: origSummary.id, originalFolderId: origSummary.folderId, snapshot: origSummary)]
                )
            }
            toastMessage = msg
        } catch {
            messages = snapshotMessages
            selectedMessageId = snapshotSelectedId
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func moveSelectedToTrash() async {
        if selectedMessageIds.count > 1 {
            await batchTrashSelected()
            return
        }
        guard let id = selectedMessageId else { return }
        await moveMessageToTrash(id: id)
    }

    public func moveMessageToTrash(id: String) async {
        let snapshotMessages = messages
        let snapshotSelectedId = selectedMessageId
        let origSummary = messages.first(where: { $0.id == id })
        let removedSubject = origSummary?.subject ?? ""
        let listBefore = filteredMessages
        let removedIdx = listBefore.firstIndex(where: { $0.id == id })
        let inTrashAlready = origSummary.flatMap { folderRole(for: $0) } == .trash
        var targetTrashFolderId: String = "trash"

        if let idx = messages.firstIndex(where: { $0.id == id }) {
            let accId = messages[idx].accountId
            if !inTrashAlready, let trashFolder = foldersByAccountId[accId]?.first(where: { $0.role == .trash }) {
                messages[idx].folderId = trashFolder.id
                targetTrashFolderId = trashFolder.id
            } else {
                messages.remove(at: idx)
            }
        }
        if selectedMessageId == id {
            advanceSelectionAfterRemoval(removedIdx: removedIdx)
        }

        do {
            if inTrashAlready {
                try await coreClient.mutateMessages(messageIds: [id], mutation: .delete(permanent: true))
                pendingUndoAction = nil
                toastMessage = "已彻底删除「\(String(removedSubject.prefix(18)))」"
            } else {
                try await coreClient.mutateMessages(messageIds: [id], mutation: .moveToFolder(folderId: targetTrashFolderId))
                let msg = "已移入废纸篓「\(String(removedSubject.prefix(18)))」"
                if let origSummary {
                    pendingUndoAction = UndoableMailAction(
                        summary: msg,
                        entries: [UndoableMailAction.Entry(messageId: origSummary.id, originalFolderId: origSummary.folderId, snapshot: origSummary)]
                    )
                }
                toastMessage = msg
            }
            await refreshFolders(for: accounts)
            await refreshAuxiliaryViewCounts()
        } catch {
            messages = snapshotMessages
            selectedMessageId = snapshotSelectedId
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
        await reloadCurrentDetailAfterListChange()
    }

    public func toggleReadSelected() async {
        guard let id = selectedMessageId else { return }
        await toggleRead(messageId: id)
    }

    public func toggleRead(messageId id: String) async {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else {
            return
        }
        let newState = !messages[idx].isRead
        messages[idx].isRead = newState
        if selectedMessageDetail?.summary.id == id {
            selectedMessageDetail?.summary.isRead = newState
        }
        if let count = serverUnreadCount, !isExcludedFromUnified(messages[idx]) {
            serverUnreadCount = max(0, count + (newState ? -1 : 1))
        }
        do {
            try await coreClient.mutateMessages(messageIds: [id], mutation: .markRead(newState))
            toastMessage = newState ? "已标为已读" : "已标为未读"
        } catch {
            if let revertIdx = messages.firstIndex(where: { $0.id == id }) {
                messages[revertIdx].isRead = !newState
            }
            if selectedMessageDetail?.summary.id == id {
                selectedMessageDetail?.summary.isRead = !newState
            }
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func toggleStarSelected() async {
        guard let id = selectedMessageId else { return }
        await toggleStar(messageId: id)
    }

    public func toggleStar(messageId id: String) async {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else {
            return
        }
        let newState = !messages[idx].isStarred
        messages[idx].isStarred = newState
        if selectedMessageDetail?.summary.id == id {
            selectedMessageDetail?.summary.isStarred = newState
        }

        do {
            try await coreClient.toggleStar(messageId: id, starred: newState)
            await refreshAuxiliaryViewCounts()
            toastMessage = newState ? "已加入星标重要" : "已取消星标"
        } catch {
            if let revertIdx = messages.firstIndex(where: { $0.id == id }) {
                messages[revertIdx].isStarred = !newState
            }
            if selectedMessageDetail?.summary.id == id {
                selectedMessageDetail?.summary.isStarred = !newState
            }
            errorMessage = FriendlyErrorTranslator.translate(error).summary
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

    public func deleteAccount(
        id: String,
        keychainStore: any KeychainStoreProtocol,
        avatarService: AccountAvatarService? = nil
    ) async {
        do {
            try? await coreClient.stopIdleWatch(accountId: id)
            try await coreClient.deleteAccount(accountId: id)
            try? keychainStore.deleteCredential(accountId: id)
            avatarService?.removeAvatarCache(forAccountId: id)
            foldersByAccountId.removeValue(forKey: id)
            messages.removeAll { $0.accountId == id }
            if case let .account(selectedId) = selectedView, selectedId == id {
                selectedView = .unified
            }
            await loadInitial()
            toastMessage = "已移除邮箱账号及其本地缓存"
        } catch {
            AppLogger.ui.error("loadInitial failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyErrorTranslator.translate(error).summary
        }
    }

    public func syncAllAccounts(
        keychainStore: any KeychainStoreProtocol,
        fullSync: Bool = false,
        manual: Bool = true,
        scheduler: BackgroundSyncScheduler? = nil
    ) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        let activeScheduler = scheduler ?? fallbackScheduler
        let report = await activeScheduler.runSyncCycle(
            accounts: accounts,
            credentialsProvider: { acc in
                if acc.authKind == .oauth2Pkce, let tokens = try? keychainStore.loadOAuthTokens(accountId: acc.id) {
                    return .oauth2(
                        accessToken: tokens.accessToken,
                        refreshToken: tokens.refreshToken,
                        expiresAt: tokens.expiresAt,
                        scope: tokens.scope
                    )
                } else if let pwd = try? keychainStore.loadPassword(accountId: acc.id) {
                    return .password(username: acc.email, secret: pwd)
                }
                return nil
            },
            syncAction: { [coreClient] acc, creds in
                try await coreClient.syncAccount(accountId: acc.id, credentials: creds, fullSync: fullSync)
            },
            manual: manual
        )

        if manual {
            await loadInitial(preservingError: report.lastErrorMessage != nil)
            errorMessage = report.lastErrorMessage
            if report.syncedCount > 0 {
                toastMessage = "已完成 \(report.syncedCount) 个邮箱同步"
            }
        } else if let err = report.lastErrorMessage, report.syncedCount == 0 && !report.failedAccounts.isEmpty {
            errorMessage = err
        }
    }

    public func handleCoreEvent(_ event: CoreEvent) async {
        await handleCoreEventBatch([event])
    }

    public func handleCoreEventBatch(_ events: [CoreEvent]) async {
        guard !events.isEmpty else { return }

        var needsMessagesRefresh = false
        var sawSyncCompleted = false

        for event in events {
            switch event {
            case .messagesChanged:
                needsMessagesRefresh = true
                hasHandledMessagesChangedInCycle = true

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
                sawSyncCompleted = true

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

        if needsMessagesRefresh {
            await performMessagesChangedRefresh()
        } else if sawSyncCompleted && !hasHandledMessagesChangedInCycle && messages.isEmpty {
            reloadDebounceTask?.cancel()
            reloadDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard let self, !Task.isCancelled else { return }
                await self.loadInitial(preservingError: true)
            }
        }

        if sawSyncCompleted {
            hasHandledMessagesChangedInCycle = false
        }
    }

    private func performMessagesChangedRefresh() async {
        do {
            let fetchLimit = UInt32(max(200, messages.count))
            let page = try await coreClient.listMessages(queryForView(selectedView, limit: fetchLimit))
            await refreshFolders(for: accounts)
            mergeMessages(page.items, replaceAll: selectedView == .unified || selectedView == .rules)
            if messages.count <= Int(fetchLimit) {
                cursorsByView[selectedView] = page.nextCursor
                self.nextCursor = page.nextCursor
            }
            let loadedExtractions = try await coreClient.listExtractions(accountId: nil, kind: nil, limit: 1000, offset: 0)
            var nextExts: [String: ExtractionResult] = [:]
            for ext in loadedExtractions {
                nextExts[ext.messageId] = ext
            }
            self.extractionsByMessageId = nextExts
            self.storageStats = try? await coreClient.getStorageStats()
            await refreshAuxiliaryViewCounts()
        } catch {
            AppLogger.ui.error("loadInitial failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = FriendlyErrorTranslator.translate(error).summary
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
            if let tid = merged.summary.threadId, !tid.isEmpty {
                let threadItems = (try? await coreClient.listThreadMessages(threadId: tid)) ?? []
                if !Task.isCancelled && selectedMessageId == id {
                    selectedThreadMessages = threadItems
                }
            } else {
                selectedThreadMessages = []
            }
        } catch {
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
            }
        }
    }
}
