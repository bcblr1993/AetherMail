import Foundation
import OSLog

public struct DiagnosticLogEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let category: String
    public let level: String
    public let message: String

    public init(id: UUID = UUID(), timestamp: Date = Date(), category: String, level: String, message: String) {
        self.id = id
        self.timestamp = timestamp
        self.category = category
        self.level = level
        self.message = message
    }

    public var formattedLine: String {
        let ts = timestamp.formatted(date: .omitted, time: .standard)
        return "[\(ts)] [\(level)] [\(category)] \(message)"
    }
}

/// Thread-safe in-memory ring buffer storing privacy-safe operational diagnostics (no PII/bodies/credentials).
public final class DiagnosticLogBuffer: @unchecked Sendable {
    public static let shared = DiagnosticLogBuffer(maxEntries: 200)

    private let lock = NSLock()
    private let maxEntries: Int
    private var entries: [DiagnosticLogEntry] = []

    public init(maxEntries: Int = 200) {
        self.maxEntries = max(10, maxEntries)
    }

    public func append(category: String, level: String, message: String) {
        lock.lock()
        defer { lock.unlock() }
        entries.append(DiagnosticLogEntry(category: category, level: level, message: message))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    public func snapshot() -> [DiagnosticLogEntry] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }

    public func clear() {
        lock.lock()
        defer { lock.unlock() }
        entries.removeAll()
    }
}

/// Lightweight, privacy-safe unified logger for AetherMail diagnostics.
/// Never log email subjects, bodies, addresses, passwords, or OAuth tokens.
public enum AppLogger {
    private static let subsystem = "com.aethermail.app"

    public static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    public static let sync = Logger(subsystem: subsystem, category: "sync")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let updater = Logger(subsystem: subsystem, category: "updater")

    public static func record(category: String, level: String = "INFO", _ message: String) {
        DiagnosticLogBuffer.shared.append(category: category, level: level, message: message)
        switch category {
        case "sync": sync.info("\(message, privacy: .public)")
        case "ui": ui.info("\(message, privacy: .public)")
        case "updater": updater.info("\(message, privacy: .public)")
        default: lifecycle.info("\(message, privacy: .public)")
        }
    }

    public static func exportDiagnosticsReport(
        appVersion: String,
        buildNumber: String,
        accountCount: Int,
        storageStats: StorageStats?,
        lastSyncSummary: String?,
        entries: [DiagnosticLogEntry] = DiagnosticLogBuffer.shared.snapshot()
    ) -> String {
        var lines: [String] = [
            "AetherMail Diagnostics Report (Privacy-Safe)",
            "Generated: \(ISO8601DateFormatter().string(from: Date()))",
            "Version: v\(appVersion) (Build \(buildNumber))",
            "OS: \(ProcessInfo.processInfo.operatingSystemVersionString)",
            "Connected Accounts: \(accountCount)",
            "Last Sync: \(lastSyncSummary ?? "N/A")"
        ]
        if let stats = storageStats {
            lines.append("Messages Indexed: \(stats.messageCount)")
            lines.append("SQLite Bytes: \(stats.sqliteBytes) (WAL: \(stats.walBytes))")
            lines.append("Blob Archive Bytes: \(stats.physicalBlobBytes) (Logical: \(stats.logicalBlobBytes), Unique: \(stats.uniqueBlobCount))")
        }
        lines.append("")
        lines.append("--- Recent Events (\(entries.count)) ---")
        for entry in entries {
            lines.append(entry.formattedLine)
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
