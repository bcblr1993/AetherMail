import Foundation
import OSLog

/// Lightweight, privacy-safe unified logger for AetherMail diagnostics.
/// Never log email subjects, bodies, addresses, passwords, or OAuth tokens.
public enum AppLogger {
    private static let subsystem = "com.aethermail.app"

    public static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
    public static let sync = Logger(subsystem: subsystem, category: "sync")
    public static let ui = Logger(subsystem: subsystem, category: "ui")
    public static let updater = Logger(subsystem: subsystem, category: "updater")
}
