import Foundation
import Observation

@MainActor
@Observable
public final class SearchViewModel {
    public static let suggestedChips: [String] = [
        "发票",
        "验证码",
        "顺丰",
        "招商银行",
        "has:attachment"
    ]

    public var isPresented: Bool = false
    public var query: String = ""
    public var results: [SearchHit] = []
    public var totalHits: UInt64 = 0
    public var tookMs: UInt64 = 0
    public var parsedQuery: ParsedSearchQuery?
    public var isSearching: Bool = false
    public var errorMessage: String?
    public var selectedHitMessageId: String?

    private let coreClient: any CoreClientProtocol
    private let debounceNanoseconds: UInt64
    private var debounceTask: Task<Void, Never>?

    public init(
        coreClient: any CoreClientProtocol,
        debounceNanoseconds: UInt64 = 120_000_000
    ) {
        self.coreClient = coreClient
        self.debounceNanoseconds = debounceNanoseconds
    }

    public func open() {
        isPresented = true
        errorMessage = nil
    }

    public func close() {
        debounceTask?.cancel()
        debounceTask = nil
        isPresented = false
    }

    public func updateQuery(_ newQuery: String) {
        query = newQuery
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(nanoseconds: self.debounceNanoseconds)
            guard !Task.isCancelled else { return }
            await self.executeSearchNow()
        }
    }

    public func insertSyntaxChip(_ chip: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            query = chip
            return
        }
        let tokens = trimmed.split(separator: " ").map(String.init)
        if tokens.contains(chip) {
            return
        }
        query = "\(trimmed) \(chip)"
    }

    public func executeSearchNow() async {
        isSearching = true
        defer { isSearching = false }
        errorMessage = nil

        do {
            let response = try await coreClient.searchMessages(
                SearchRequest(query: query, accountId: nil, limit: 40, offset: 0, highlight: true)
            )
            results = response.hits
            totalHits = response.totalHits
            tookMs = response.tookMs
            parsedQuery = response.parsedQuery
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func selectResult(_ hit: SearchHit, onJump: ((String) async -> Void)? = nil) async {
        selectedHitMessageId = hit.message.id
        close()
        await onJump?(hit.message.id)
    }
}
