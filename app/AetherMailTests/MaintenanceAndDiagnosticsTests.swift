import XCTest
@testable import AetherMail

@MainActor
final class MaintenanceAndDiagnosticsTests: XCTestCase {
    func testDiagnosticLogBufferCapacityAndReportExport() {
        let buf = DiagnosticLogBuffer(maxEntries: 12)
        for i in 1...20 {
            buf.append(category: "sync", level: "INFO", message: "tick \(i)")
        }
        let snap = buf.snapshot()
        XCTAssertEqual(snap.count, 12)
        XCTAssertEqual(snap.first?.message, "tick 9")
        XCTAssertEqual(snap.last?.message, "tick 20")

        let report = AppLogger.exportDiagnosticsReport(
            appVersion: "1.9.0",
            buildNumber: "13",
            accountCount: 3,
            storageStats: nil,
            lastSyncSummary: "已同步 3 个邮箱",
            entries: snap
        )
        XCTAssertTrue(report.contains("Version: v1.9.0 (Build 13)"))
        XCTAssertTrue(report.contains("tick 20"))
    }

    func testRealCoreCompactStorageRPC() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-compact-rpc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: false))
        let res = try await client.compactStorage(reextractSmartData: true)
        XCTAssertGreaterThan(res.sqliteBytesAfter, 0)
        XCTAssertEqual(res.reextractedMessages, 0)
    }
}
