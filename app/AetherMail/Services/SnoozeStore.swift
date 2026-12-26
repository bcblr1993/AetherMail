import Foundation

public enum SnoozePreset: String, CaseIterable, Sendable {
    case oneHour
    case laterToday
    case tomorrowMorning
    case nextMonday

    public var title: String {
        switch self {
        case .oneHour: return "1 小时后"
        case .laterToday: return "今天 18:00"
        case .tomorrowMorning: return "明天 09:00"
        case .nextMonday: return "下周一 09:00"
        }
    }

    public func targetDate(from now: Date = Date(), calendar: Calendar = .current) -> Date {
        switch self {
        case .oneHour:
            return now.addingTimeInterval(3600)
        case .laterToday:
            var comps = calendar.dateComponents([.year, .month, .day], from: now)
            comps.hour = 18
            comps.minute = 0
            if let today6 = calendar.date(from: comps), today6 > now.addingTimeInterval(600) {
                return today6
            }
            return now.addingTimeInterval(3 * 3600)
        case .tomorrowMorning:
            let tomorrow = calendar.date(byAdding: .day, value: 1, to: now) ?? now.addingTimeInterval(86400)
            var comps = calendar.dateComponents([.year, .month, .day], from: tomorrow)
            comps.hour = 9
            comps.minute = 0
            return calendar.date(from: comps) ?? tomorrow
        case .nextMonday:
            var comps = DateComponents()
            comps.weekday = 2 // Monday
            comps.hour = 9
            comps.minute = 0
            if let next = calendar.nextDate(after: now, matching: comps, matchingPolicy: .nextTime) {
                return next
            }
            return now.addingTimeInterval(7 * 86400)
        }
    }
}

public struct SnoozeEntry: Codable, Equatable, Identifiable, Sendable {
    public var id: String { messageId }
    public let messageId: String
    public let originalFolderId: String
    public let subject: String
    public let remindAt: Date

    public init(messageId: String, originalFolderId: String, subject: String, remindAt: Date) {
        self.messageId = messageId
        self.originalFolderId = originalFolderId
        self.subject = subject
        self.remindAt = remindAt
    }
}

/// Persists snoozed email reminders locally in JSON for deterministic, zero-migration resurfacing.
public final class SnoozeStore: @unchecked Sendable {
    private let fileURL: URL?
    private let lock = NSLock()
    private var entries: [String: SnoozeEntry] = [:]

    public init(fileURL: URL? = nil) {
        self.fileURL = fileURL
        loadFromDisk()
    }

    public func allEntries() -> [SnoozeEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries.values.sorted { $0.remindAt < $1.remindAt }
    }

    public func entry(for messageId: String) -> SnoozeEntry? {
        lock.lock()
        defer { lock.unlock() }
        return entries[messageId]
    }

    public func snooze(_ entry: SnoozeEntry) {
        lock.lock()
        entries[entry.messageId] = entry
        let snapshot = Array(entries.values)
        lock.unlock()
        saveToDisk(snapshot)
    }

    @discardableResult
    public func remove(messageId: String) -> SnoozeEntry? {
        lock.lock()
        let removed = entries.removeValue(forKey: messageId)
        let snapshot = Array(entries.values)
        lock.unlock()
        if removed != nil {
            saveToDisk(snapshot)
        }
        return removed
    }

    public func popDueEntries(asOf now: Date = Date()) -> [SnoozeEntry] {
        lock.lock()
        let due = entries.values.filter { $0.remindAt <= now }.sorted { $0.remindAt < $1.remindAt }
        for item in due {
            entries.removeValue(forKey: item.messageId)
        }
        let snapshot = Array(entries.values)
        lock.unlock()
        if !due.isEmpty {
            saveToDisk(snapshot)
        }
        return due
    }

    private func loadFromDisk() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let decoded = try? CoreJSON.makeDecoder().decode([SnoozeEntry].self, from: data) else {
            return
        }
        lock.lock()
        entries = Dictionary(uniqueKeysWithValues: decoded.map { ($0.messageId, $0) })
        lock.unlock()
    }

    private func saveToDisk(_ items: [SnoozeEntry]) {
        guard let fileURL else { return }
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? CoreJSON.makeEncoder().encode(items) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
