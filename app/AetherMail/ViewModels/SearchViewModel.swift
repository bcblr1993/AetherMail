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
    private var activeSearchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0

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
        activeSearchTask?.cancel()
        activeSearchTask = nil
        isPresented = false
    }

    public func clearQuery() {
        debounceTask?.cancel()
        debounceTask = nil
        activeSearchTask?.cancel()
        activeSearchTask = nil
        searchGeneration &+= 1
        query = ""
        results = []
        totalHits = 0
        tookMs = 0
        parsedQuery = nil
        errorMessage = nil
        isSearching = false
    }

    public func updateQuery(_ newQuery: String) {
        query = newQuery
        debounceTask?.cancel()
        if newQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            activeSearchTask?.cancel()
            activeSearchTask = nil
            searchGeneration &+= 1
            results = []
            totalHits = 0
            tookMs = 0
            parsedQuery = nil
            errorMessage = nil
            isSearching = false
            return
        }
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
        activeSearchTask?.cancel()
        searchGeneration &+= 1
        let gen = searchGeneration
        let requestedQuery = query

        isSearching = true
        errorMessage = nil

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.searchGeneration == gen {
                    self.isSearching = false
                }
            }
            do {
                let response = try await self.coreClient.searchMessages(
                    SearchRequest(query: requestedQuery, accountId: nil, limit: 40, offset: 0, highlight: true)
                )
                guard !Task.isCancelled, self.searchGeneration == gen else { return }
                self.results = response.hits
                self.totalHits = response.totalHits
                self.tookMs = response.tookMs
                self.parsedQuery = response.parsedQuery
            } catch {
                guard !Task.isCancelled, self.searchGeneration == gen else { return }
                self.errorMessage = FriendlyErrorTranslator.translate(error).summary
            }
        }
        activeSearchTask = task
        await task.value
    }

    public func selectResult(_ hit: SearchHit, onJump: ((String) async -> Void)? = nil) async {
        selectedHitMessageId = hit.message.id
        close()
        await onJump?(hit.message.id)
    }
}
