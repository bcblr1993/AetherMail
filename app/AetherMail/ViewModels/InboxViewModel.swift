import Foundation
import Observation

@MainActor
@Observable
public final class InboxViewModel {
    public var selectedView: SidebarView = .unified
    public var quickFilter: QuickFilterChip = .all
    public var accounts: [AccountConfig] = []
    public var messages: [MessageSummary] = []
    public var selectedMessageId: String?
    public var selectedMessageDetail: MessageDetail?
    public var extractionsByMessageId: [String: ExtractionResult] = [:]
    public var storageStats: StorageStats?
    public var isLoading: Bool = false
    public var errorMessage: String?
    public var toastMessage: String?

    private let coreClient: any CoreClientProtocol
    private var detailLoadTask: Task<Void, Never>?

    public init(coreClient: any CoreClientProtocol) {
        self.coreClient = coreClient
    }

    public var filteredMessages: [MessageSummary] {
        messages.filter { msg in
            switch selectedView {
            case .unified, .rules:
                break
            case .starred:
                if !msg.isStarred { return false }
            case .otp:
                if msg.category != .otp { return false }
            case .bill:
                if msg.category != .bill { return false }
            case .logistics:
                if msg.category != .logistics { return false }
            case let .account(accountId):
                if msg.accountId != accountId { return false }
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

    public var unifiedCount: Int { messages.count }
    public var starredCount: Int { messages.filter(\.isStarred).count }
    public var otpCount: Int { messages.filter { $0.category == .otp }.count }
    public var inTransitLogisticsCount: Int { messages.filter { $0.category == .logistics }.count }

    public var totalBillsFormatted: String {
        var totalCents: Int64 = 0
        for ext in extractionsByMessageId.values {
            if case let .bill(bill) = ext.data {
                if let minor = bill.amountMinorUnits {
                    totalCents += minor
                } else if let decimal = Double(bill.amount) {
                    totalCents += Int64((decimal * 100.0).rounded())
                }
            }
        }
        if totalCents == 0 {
            return "¥0"
        }
        let yuan = Double(totalCents) / 100.0
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let fractionDigits = (totalCents % 100 == 0) ? 0 : 2
        formatter.minimumFractionDigits = fractionDigits
        formatter.maximumFractionDigits = fractionDigits
        return "¥" + (formatter.string(from: NSNumber(value: yuan)) ?? String(format: "%.2f", yuan))
    }

    public func loadInitial() async {
        isLoading = true
        defer { isLoading = false }
        errorMessage = nil

        do {
            async let accountsTask = coreClient.listAccounts()
            async let messagesTask = coreClient.listMessages(ListMessagesQuery(limit: 200))
            async let extractionsTask = coreClient.listExtractions(accountId: nil, kind: nil, limit: 200, offset: 0)

            let (loadedAccounts, page, loadedExtractions) = try await (accountsTask, messagesTask, extractionsTask)
            self.accounts = loadedAccounts
            self.messages = page.items.sorted { $0.receivedAt > $1.receivedAt }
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

        messages.removeAll { $0.id == id }
        let listAfter = filteredMessages
        if let removedIdx, !listAfter.isEmpty {
            let nextIdx = min(removedIdx, listAfter.count - 1)
            selectedMessageId = listAfter[nextIdx].id
        } else {
            selectedMessageId = listAfter.first?.id
        }

        do {
            try await coreClient.archiveMessages(messageIds: [id], archiveFolderId: nil)
            toastMessage = "已归档「\(String(removedSubject.prefix(18)))」"
        } catch {
            errorMessage = error.localizedDescription
        }

        if let nextId = selectedMessageId {
            await loadDetail(for: nextId)
        } else {
            selectedMessageDetail = nil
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
            messages[idx].isStarred = !newState
            errorMessage = error.localizedDescription
        }
    }

    public func handleCoreEvent(_ event: CoreEvent) async {
        switch event {
        case .messagesChanged:
            do {
                let page = try await coreClient.listMessages(ListMessagesQuery(limit: 200))
                self.messages = page.items.sorted { $0.receivedAt > $1.receivedAt }
                let loadedExtractions = try await coreClient.listExtractions(accountId: nil, kind: nil, limit: 200, offset: 0)
                for ext in loadedExtractions {
                    self.extractionsByMessageId[ext.messageId] = ext
                }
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
            await loadInitial()

        case let .syncFailed(_, error, authExpired):
            errorMessage = authExpired ? "账号授权已过期，请重新登录：\(error)" : error

        default:
            break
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
