import CryptoKit
import Foundation
import Network
import XCTest
@testable import AetherMail

private final class OncePortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let cont: CheckedContinuation<UInt16, Error>

    init(_ cont: CheckedContinuation<UInt16, Error>) {
        self.cont = cont
    }

    func resolve(_ result: Result<UInt16, Error>) {
        lock.lock()
        guard !done else {
            lock.unlock()
            return
        }
        done = true
        lock.unlock()
        cont.resume(with: result)
    }
}

final class MockHTTPUpdateServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aethermail.test.updateserver")
    let port: UInt16

    var routes: [String: (status: String, contentType: String, body: Data)] = [:]
    private let statsLock = NSLock()
    private var hitCounts: [String: Int] = [:]
    private var pathDelaysMs: [String: Int] = [:]

    func hitCount(for path: String) -> Int {
        statsLock.lock()
        defer { statsLock.unlock() }
        return hitCounts[path] ?? 0
    }

    func setDelayMs(_ ms: Int, for path: String) {
        statsLock.lock()
        pathDelaysMs[path] = ms
        statsLock.unlock()
    }

    init() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener
        let q = self.queue
        var boundPort: UInt16 = 0
        listener.newConnectionHandler = { _ in }
        boundPort = try await withCheckedThrowingContinuation { cont in
            let box = OncePortBox(cont)
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue {
                    box.resolve(.success(p))
                } else if case let .failed(err) = state {
                    box.resolve(.failure(err))
                }
            }
            listener.start(queue: q)
        }
        self.port = boundPort
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
    }

    var baseURL: String { "http://127.0.0.1:\(port)" }

    func stop() {
        listener.cancel()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else {
                conn.cancel()
                return
            }
            let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = raw.split(separator: "\r\n", maxSplits: 1).first ?? ""
            let path = firstLine.split(separator: " ").dropFirst().first.map(String.init) ?? "/"

            let entry = self.routes[path] ?? ("404 Not Found", "text/plain", Data("not found".utf8))
            self.statsLock.lock()
            self.hitCounts[path, default: 0] += 1
            let delayMs = self.pathDelaysMs[path] ?? 0
            self.statsLock.unlock()

            let headers = "HTTP/1.1 \(entry.status)\r\nContent-Type: \(entry.contentType)\r\nContent-Length: \(entry.body.count)\r\nConnection: close\r\n\r\n"
            var payload = Data(headers.utf8)
            payload.append(entry.body)
            let sendResponse = {
                conn.send(content: payload, completion: .contentProcessed { _ in
                    conn.cancel()
                })
            }
            if delayMs > 0 {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: sendResponse)
            } else {
                sendResponse()
            }
        }
    }
}

@MainActor
final class AppUpdaterTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-updater-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeDummyApp(at dir: URL, versionMarker: String) throws -> URL {
        let appURL = dir.appendingPathComponent("AetherMail.app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try versionMarker.write(to: appURL.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>com.aethermail.app</string>
          <key>CFBundleShortVersionString</key><string>\(versionMarker)</string>
        </dict></plist>
        """
        try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
        return appURL
    }

    private func zipBundle(appURL: URL, to zipURL: URL) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        proc.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", appURL.path, zipURL.path]
        try proc.run()
        proc.waitUntilExit()
        XCTAssertEqual(proc.terminationStatus, 0)
    }

    func testSemVerComparisonAndBuildTieBreaker() {
        XCTAssertLessThan(SemVer(parsing: "1.0.0")!, SemVer(parsing: "1.1.0")!)
        XCTAssertLessThan(SemVer(parsing: "v1.1.0")!, SemVer(parsing: "v1.2.0")!)
        XCTAssertLessThan(SemVer(parsing: "1.1.9")!, SemVer(parsing: "1.2.0")!)
        XCTAssertEqual(SemVer(parsing: "v1.1.0"), SemVer(parsing: "1.1"))

        let newer = AppcastManifest(version: "1.2.0", build: 3, notesMarkdown: "", downloadUrl: "https://example.com/a.zip", sha256: "abc")
        let sameVerNewerBuild = AppcastManifest(version: "1.1.0", build: 5, notesMarkdown: "", downloadUrl: "https://example.com/a.zip", sha256: "abc")
        let sameVerSameBuild = AppcastManifest(version: "1.1.0", build: 2, notesMarkdown: "", downloadUrl: "https://example.com/a.zip", sha256: "abc")

        XCTAssertTrue(AppUpdaterService.isNewer(manifest: newer, currentVersion: "1.1.0", currentBuild: 2))
        XCTAssertTrue(AppUpdaterService.isNewer(manifest: sameVerNewerBuild, currentVersion: "1.1.0", currentBuild: 2))
        XCTAssertFalse(AppUpdaterService.isNewer(manifest: sameVerSameBuild, currentVersion: "1.1.0", currentBuild: 2))
    }

    func testLocalhostMockServerDetectsUpdateDownloadVerifiesSHA256AndSwapsApp() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, versionMarker: "1.1.0")
        let newApp = try makeDummyApp(at: srcDir, versionMarker: "1.2.0")
        let zipURL = workDir.appendingPathComponent("AetherMail-1.2.0-arm64.zip")
        try zipBundle(appURL: newApp, to: zipURL)

        let zipData = try Data(contentsOf: zipURL)
        let sha = try AppUpdaterService.sha256Hex(of: zipURL)

        let server = try await MockHTTPUpdateServer()
        defer { server.stop() }

        let manifest = AppcastManifest(
            version: "1.2.0",
            build: 3,
            releaseDate: "2026-12-06T12:00:00Z",
            notesMarkdown: "- Online update verified",
            downloadUrl: "\(server.baseURL)/AetherMail-1.2.0-arm64.zip",
            sha256: sha,
            sizeBytes: UInt64(zipData.count),
            minMacos: "15.0"
        )
        server.routes["/appcast.json"] = ("200 OK", "application/json", try JSONEncoder().encode(manifest))
        server.routes["/AetherMail-1.2.0-arm64.zip"] = ("200 OK", "application/zip", zipData)

        let suiteName = "com.aethermail.tests.updater.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let updater = AppUpdaterService(
            currentVersion: "1.1.0",
            currentBuild: 2,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        await updater.checkForUpdates(userInitiated: true)
        XCTAssertEqual(updater.state, .available(manifest))

        await updater.downloadAndInstallUpdate(autoRelaunch: false)
        // Allow detached swap script a short moment to complete ditto replacement
        try await Task.sleep(nanoseconds: 400_000_000)

        let installedMarker = try String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(installedMarker, "1.2.0")

        // When current version matches manifest, checkForUpdates reports upToDate
        let upToDateChecker = AppUpdaterService(
            currentVersion: "1.2.0",
            currentBuild: 3,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )
        await upToDateChecker.checkForUpdates(userInitiated: false)
        XCTAssertEqual(upToDateChecker.state, .upToDate(currentVersion: "1.2.0"))
    }

    func testCorruptedSHA256RejectsUpdateWithoutTouchingTargetApp() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, versionMarker: "1.1.0")
        let newApp = try makeDummyApp(at: srcDir, versionMarker: "1.2.0")
        let zipURL = workDir.appendingPathComponent("AetherMail-bad.zip")
        try zipBundle(appURL: newApp, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)

        let server = try await MockHTTPUpdateServer()
        defer { server.stop() }

        let badManifest = AppcastManifest(
            version: "1.2.0",
            build: 3,
            notesMarkdown: "",
            downloadUrl: "\(server.baseURL)/bad.zip",
            sha256: "0000000000000000000000000000000000000000000000000000000000000000",
            sizeBytes: UInt64(zipData.count)
        )
        server.routes["/appcast.json"] = ("200 OK", "application/json", try JSONEncoder().encode(badManifest))
        server.routes["/bad.zip"] = ("200 OK", "application/zip", zipData)

        let suiteName = "com.aethermail.tests.updater.bad.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let updater = AppUpdaterService(
            currentVersion: "1.1.0",
            currentBuild: 2,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        await updater.checkForUpdates(userInitiated: false)
        await updater.downloadAndInstallUpdate(autoRelaunch: false)

        if case let .failed(errMsg) = updater.state {
            XCTAssertTrue(errMsg.contains("SHA-256"))
        } else {
            XCTFail("Expected .failed state on SHA-256 mismatch, got \(updater.state)")
        }

        let marker = try String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(marker, "1.1.0", "Target app must remain untouched on checksum failure")
    }

    func testReadOnlyVolumesMountReturnsFriendlyError() async throws {
        let suiteName = "com.aethermail.tests.updater.ro.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let updater = AppUpdaterService(
            currentVersion: "1.1.0",
            currentBuild: 2,
            feedURL: "https://example.com/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults,
            targetAppURLProvider: { URL(fileURLWithPath: "/Volumes/AetherMail 1.1.0/AetherMail.app") }
        )

        let manifest = AppcastManifest(
            version: "1.2.0",
            build: 3,
            notesMarkdown: "",
            downloadUrl: "https://example.com/AetherMail.zip",
            sha256: "abc"
        )
        do {
            _ = try await updater.downloadAndVerify(manifest)
            XCTFail("Expected readOnlyInstallVolume error")
        } catch let err as UpdaterError {
            guard case .readOnlyInstallVolume = err else {
                XCTFail("Unexpected error: \(err)")
                return
            }
        }
    }

    func testSingleFlightPreventsDuplicateConcurrentDownloads() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, versionMarker: "1.2.0")
        let newApp = try makeDummyApp(at: srcDir, versionMarker: "1.3.0")
        let zipURL = workDir.appendingPathComponent("AetherMail-1.3.0-arm64.zip")
        try zipBundle(appURL: newApp, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)
        let sha = try AppUpdaterService.sha256Hex(of: zipURL)

        let server = try await MockHTTPUpdateServer()
        defer { server.stop() }

        let manifest = AppcastManifest(
            version: "1.3.0",
            build: 5,
            releaseDate: "2026-12-06T12:00:00Z",
            notesMarkdown: "- Single-flight download verified",
            downloadUrl: "\(server.baseURL)/update.zip",
            sha256: sha,
            sizeBytes: UInt64(zipData.count),
            minMacos: "15.0"
        )
        server.routes["/appcast.json"] = ("200 OK", "application/json", try JSONEncoder().encode(manifest))
        server.routes["/update.zip"] = ("200 OK", "application/zip", zipData)
        server.setDelayMs(250, for: "/update.zip")

        let suiteName = "com.aethermail.tests.updater.singleflight.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let updater = AppUpdaterService(
            currentVersion: "1.2.0",
            currentBuild: 3,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        await updater.checkForUpdates(userInitiated: false)
        XCTAssertEqual(updater.state, .available(manifest))

        let firstInstall = Task { @MainActor in
            await updater.downloadAndInstallUpdate(autoRelaunch: false)
        }
        try await Task.sleep(nanoseconds: 40_000_000)

        let duplicateCheck = Task { @MainActor in
            await updater.checkForUpdates(userInitiated: true)
        }
        let duplicateInstall = Task { @MainActor in
            await updater.downloadAndInstallUpdate(autoRelaunch: false)
        }

        await firstInstall.value
        await duplicateCheck.value
        await duplicateInstall.value

        try await Task.sleep(nanoseconds: 450_000_000)

        XCTAssertEqual(server.hitCount(for: "/appcast.json"), 1)
        XCTAssertEqual(server.hitCount(for: "/update.zip"), 1)
        let installedMarker = try String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(installedMarker, "1.3.0")
    }
}
