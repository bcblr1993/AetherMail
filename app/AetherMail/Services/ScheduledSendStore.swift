import Foundation

public struct ScheduledSendItem: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public var compose: ComposeMessage
    public var scheduledAt: Date
    public var createdAt: Date
    public var lastError: String?

    public init(
        id: String = UUID().uuidString,
        compose: ComposeMessage,
        scheduledAt: Date,
        createdAt: Date = Date(),
        lastError: String? = nil
    ) {
        self.id = id
        self.compose = compose
        self.scheduledAt = scheduledAt
        self.createdAt = createdAt
        self.lastError = lastError
    }
}

/// Thread-safe JSON-persisted queue for scheduled outbound emails.
public final class ScheduledSendStore: @unchecked Sendable {
    private let fileURL: URL?
    private let lock = NSLock()
    private var items: [String: ScheduledSendItem] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        loadFromDisk()
    }

    public func allItems() -> [ScheduledSendItem] {
        lock.lock()
        defer { lock.unlock() }
        return items.values.sorted { $0.scheduledAt < $1.scheduledAt }
    }

    public func enqueue(_ item: ScheduledSendItem) {
        lock.lock()
        items[item.id] = item
        let snapshot = Array(items.values)
        lock.unlock()
        saveToDisk(snapshot)
    }

    @discardableResult
    public func remove(id: String) -> ScheduledSendItem? {
        lock.lock()
        let removed = items.removeValue(forKey: id)
        let snapshot = Array(items.values)
        lock.unlock()
        if removed != nil {
            saveToDisk(snapshot)
        }
        return removed
    }

    public func markError(id: String, error: String?) {
        lock.lock()
        if var existing = items[id] {
            existing.lastError = error
            items[id] = existing
            let snapshot = Array(items.values)
            lock.unlock()
            saveToDisk(snapshot)
            return
        }
        lock.unlock()
    }

    public func dueItems(asOf now: Date = Date()) -> [ScheduledSendItem] {
        lock.lock()
        defer { lock.unlock() }
        return items.values
            .filter { $0.scheduledAt <= now }
            .sorted { $0.scheduledAt < $1.scheduledAt }
    }

    private func loadFromDisk() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let decoded = try? CoreJSON.makeDecoder().decode([ScheduledSendItem].self, from: data) else {
            return
        }
        lock.lock()
        items = Dictionary(uniqueKeysWithValues: decoded.map { ($0.id, $0) })
        lock.unlock()
    }

    private func saveToDisk(_ list: [ScheduledSendItem]) {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? CoreJSON.makeEncoder().encode(list) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
