import CryptoKit
import Foundation
import Network
import XCTest
@testable import AetherMail

private final class OncePortResolver: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private let cont: CheckedContinuation<UInt16, Error>

    init(_ cont: CheckedContinuation<UInt16, Error>) {
        self.cont = cont
    }

    func resolve(_ result: Result<UInt16, Error>) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        lock.unlock()
        cont.resume(with: result)
    }
}

private final class StreamingLoopbackUpdateServer: @unchecked Sendable {
    enum RouteBehavior: Sendable {
        case json(Data)
        case stream(data: Data, chunkSize: Int, chunkDelayMs: Int, abortAfterChunks: Int?)
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aethermail.test.streamingupdater")
    let port: UInt16

    private let lock = NSLock()
    private var routes: [String: [RouteBehavior]] = [:]
    private var stickyRoutes: [String: RouteBehavior] = [:]
    private var hitCounts: [String: Int] = [:]

    var baseURL: String { "http://127.0.0.1:\(port)" }

    init() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener
        let q = self.queue
        listener.newConnectionHandler = { _ in }
        let boundPort = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
            let resolver = OncePortResolver(cont)
            listener.stateUpdateHandler = { state in
                if case .ready = state, let p = listener.port?.rawValue {
                    resolver.resolve(.success(p))
                } else if case let .failed(err) = state {
                    resolver.resolve(.failure(err))
                }
            }
            listener.start(queue: q)
        }
        self.port = boundPort
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
    }

    func stop() {
        listener.cancel()
    }

    func setRoute(_ path: String, behavior: RouteBehavior) {
        lock.lock()
        stickyRoutes[path] = behavior
        lock.unlock()
    }

    func enqueueRoute(_ path: String, behaviors: [RouteBehavior]) {
        lock.lock()
        routes[path] = behaviors
        lock.unlock()
    }

    func hitCount(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return hitCounts[path] ?? 0
    }

    private func nextBehavior(for path: String) -> RouteBehavior? {
        lock.lock()
        defer { lock.unlock() }
        hitCounts[path, default: 0] += 1
        if var queued = routes[path], !queued.isEmpty {
            let next = queued.removeFirst()
            routes[path] = queued
            return next
        }
        return stickyRoutes[path]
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

            guard let behavior = self.nextBehavior(for: path) else {
                let notFound = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nnot found".utf8)
                conn.send(content: notFound, completion: .contentProcessed { _ in conn.cancel() })
                return
            }

            switch behavior {
            case let .json(body):
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var payload = Data(headers.utf8)
                payload.append(body)
                conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })

            case let .stream(data, chunkSize, chunkDelayMs, abortAfterChunks):
                let headers = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                conn.send(content: Data(headers.utf8), completion: .contentProcessed { [weak self] err in
                    guard let self, err == nil else {
                        conn.cancel()
                        return
                    }
                    self.sendChunk(
                        conn: conn,
                        data: data,
                        offset: 0,
                        chunkIndex: 0,
                        chunkSize: max(1024, chunkSize),
                        chunkDelayMs: chunkDelayMs,
                        abortAfterChunks: abortAfterChunks
                    )
                })
            }
        }
    }

    private func sendChunk(
        conn: NWConnection,
        data: Data,
        offset: Int,
        chunkIndex: Int,
        chunkSize: Int,
        chunkDelayMs: Int,
        abortAfterChunks: Int?
    ) {
        if let abortAfterChunks, chunkIndex >= abortAfterChunks {
            conn.forceCancel()
            return
        }
        guard offset < data.count else {
            conn.send(content: nil, isComplete: true, completion: .contentProcessed { _ in conn.cancel() })
            return
        }
        let end = min(data.count, offset + chunkSize)
        let slice = data.subdata(in: offset..<end)
        let sendBlock = { [weak self] in
            guard let self else {
                conn.cancel()
                return
            }
            conn.send(content: slice, completion: .contentProcessed { [weak self] err in
                guard let self, err == nil else {
                    conn.cancel()
                    return
                }
                self.sendChunk(
                    conn: conn,
                    data: data,
                    offset: end,
                    chunkIndex: chunkIndex + 1,
                    chunkSize: chunkSize,
                    chunkDelayMs: chunkDelayMs,
                    abortAfterChunks: abortAfterChunks
                )
            })
        }
        if chunkDelayMs > 0 {
            queue.asyncAfter(deadline: .now() + .milliseconds(chunkDelayMs), execute: sendBlock)
        } else {
            sendBlock()
        }
    }
}

@MainActor
final class UpdaterEndToEndTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-updater-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeIsolatedDefaults() throws -> UserDefaults {
        let suite = "com.aethermail.tests.updater.e2e.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suite)
        }
        return defaults
    }

    private func makeDummyApp(at dir: URL, version: String, payloadBytes: Int = 262_144) throws -> URL {
        let appURL = dir.appendingPathComponent("AetherMail.app", isDirectory: true)
        let macOSDir = appURL.appendingPathComponent("Contents/MacOS", isDirectory: true)
        let resDir = appURL.appendingPathComponent("Contents/Resources", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: resDir, withIntermediateDirectories: true)
        try version.write(to: appURL.appendingPathComponent("Contents/version.txt"), atomically: true, encoding: .utf8)

        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
          <key>CFBundleIdentifier</key><string>com.aethermail.app</string>
          <key>CFBundleShortVersionString</key><string>\(version)</string>
        </dict></plist>
        """
        try plist.write(to: appURL.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)

        // Deterministic incompressible bytes so zip stays large enough to stream multiple chunks
        var raw = Data(count: payloadBytes)
        raw.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var state: UInt64 = 0x9E37_79B9_7F4A_7C15
            for i in 0..<payloadBytes {
                state ^= state >> 12
                state ^= state << 25
                state ^= state >> 27
                base[i] = UInt8(truncatingIfNeeded: state &* 0x2545_F491_4F6C_DD1D)
            }
        }
        try raw.write(to: resDir.appendingPathComponent("payload.bin"))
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

    private func waitUntil(timeout: TimeInterval = 8.0, condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 25_000_000)
        }
        return condition()
    }

    // MARK: - 1. Check -> Discover -> Background Download -> Re-Check / Re-Click Strict Single-Flight

    func testCheckDiscoverBackgroundDownloadStrictSingleFlightAndProgressPreservation() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, version: "1.4.1", payloadBytes: 4_096)
        let newApp = try makeDummyApp(at: srcDir, version: "1.5.0", payloadBytes: 320_000)
        let zipURL = workDir.appendingPathComponent("AetherMail-1.5.0-arm64.zip")
        try zipBundle(appURL: newApp, to: zipURL)

        let zipData = try Data(contentsOf: zipURL)
        let sha = try AppUpdaterService.sha256Hex(of: zipURL)

        let server = try await StreamingLoopbackUpdateServer()
        defer { server.stop() }

        let manifest = AppcastManifest(
            version: "1.5.0",
            build: 12,
            releaseDate: "2026-12-06T12:00:00Z",
            notesMarkdown: "- Streaming E2E single-flight verification",
            downloadUrl: "\(server.baseURL)/update-stream.zip",
            sha256: sha,
            sizeBytes: UInt64(zipData.count),
            minMacos: "15.0"
        )
        server.setRoute("/appcast.json", behavior: .json(try JSONEncoder().encode(manifest)))
        server.setRoute(
            "/update-stream.zip",
            behavior: .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 35, abortAfterChunks: nil)
        )

        let defaults = try makeIsolatedDefaults()
        let updater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        // Check -> Discover
        await updater.checkForUpdates(userInitiated: true)
        XCTAssertEqual(updater.state, .available(manifest))
        XCTAssertTrue(updater.isPresented)

        // Start download
        let primaryTask = Task { @MainActor in
            await updater.downloadAndInstallUpdate(autoRelaunch: false)
        }

        // Wait until mid-stream progress is observed (> 0 and < 1)
        var observedProgress: Double = -1
        let sawMidProgress = await waitUntil(timeout: 5.0) {
            if case let .downloading(p) = updater.state, p > 0.05 && p < 0.99 {
                observedProgress = p
                return true
            }
            return false
        }
        XCTAssertTrue(sawMidProgress, "Expected live downloading progress between 0.05 and 0.99, got \(updater.state)")

        // Move to background, then re-check & re-click download concurrently
        updater.isPresented = false
        let recheckTask = Task { @MainActor in
            await updater.checkForUpdates(userInitiated: true)
        }
        let reclickTask = Task { @MainActor in
            await updater.downloadAndInstallUpdate(autoRelaunch: false)
        }

        try? await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertTrue(updater.isPresented, "Re-checking / re-clicking during background download should reopen update modal")
        switch updater.state {
        case let .downloading(currentProgress):
            XCTAssertGreaterThanOrEqual(currentProgress, observedProgress, "Progress must be preserved and never reset")
        case .verifying, .readyToInstall, .installing:
            break
        default:
            XCTFail("Unexpected state during single-flight re-check/re-click: \(updater.state)")
        }

        await primaryTask.value
        await recheckTask.value
        await reclickTask.value

        let swapped = await waitUntil(timeout: 3.0) {
            (try? String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)) == "1.5.0"
        }
        XCTAssertTrue(swapped, "Target app must be upgraded to 1.5.0")
        XCTAssertEqual(server.hitCount(for: "/appcast.json"), 1, "Strict single-flight: appcast check must not re-run")
        XCTAssertEqual(server.hitCount(for: "/update-stream.zip"), 1, "Strict single-flight: only 1 download task may hit server")
    }

    // MARK: - 2. SHA-256 Mismatch Rejection

    func testSHA256MismatchRejectionPreservesTargetApp() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, version: "1.4.1", payloadBytes: 4_096)
        let newApp = try makeDummyApp(at: srcDir, version: "1.5.0", payloadBytes: 64_000)
        let zipURL = workDir.appendingPathComponent("corrupt.zip")
        try zipBundle(appURL: newApp, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)

        let server = try await StreamingLoopbackUpdateServer()
        defer { server.stop() }

        let badManifest = AppcastManifest(
            version: "1.5.0",
            build: 12,
            notesMarkdown: "",
            downloadUrl: "\(server.baseURL)/corrupt.zip",
            sha256: String(repeating: "a", count: 64),
            sizeBytes: UInt64(zipData.count)
        )
        server.setRoute("/appcast.json", behavior: .json(try JSONEncoder().encode(badManifest)))
        server.setRoute(
            "/corrupt.zip",
            behavior: .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 10, abortAfterChunks: nil)
        )

        let defaults = try makeIsolatedDefaults()
        let updater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        await updater.checkForUpdates(userInitiated: false)
        await updater.downloadAndInstallUpdate(autoRelaunch: false)

        guard case let .failed(msg) = updater.state else {
            XCTFail("Expected .failed state on SHA-256 mismatch, got \(updater.state)")
            return
        }
        XCTAssertTrue(msg.contains("SHA-256"))
        let marker = try String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(marker, "1.4.1")
    }

    // MARK: - 3. Valid SHA-256 Verification -> Ready To Install

    func testValidSHA256VerificationTransitionsToReadyToInstall() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, version: "1.4.1", payloadBytes: 4_096)
        let newApp = try makeDummyApp(at: srcDir, version: "1.5.1", payloadBytes: 64_000)
        let zipURL = workDir.appendingPathComponent("valid.zip")
        try zipBundle(appURL: newApp, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)
        let sha = try AppUpdaterService.sha256Hex(of: zipURL)

        let server = try await StreamingLoopbackUpdateServer()
        defer { server.stop() }

        let manifest = AppcastManifest(
            version: "1.5.1",
            build: 13,
            notesMarkdown: "- Valid SHA-256 check",
            downloadUrl: "\(server.baseURL)/valid.zip",
            sha256: sha,
            sizeBytes: UInt64(zipData.count)
        )
        server.setRoute("/appcast.json", behavior: .json(try JSONEncoder().encode(manifest)))
        server.setRoute(
            "/valid.zip",
            behavior: .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 10, abortAfterChunks: nil)
        )

        let defaults = try makeIsolatedDefaults()
        let updater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        await updater.checkForUpdates(userInitiated: true)
        XCTAssertEqual(updater.state, .available(manifest))

        let extractedApp = try await updater.downloadAndVerify(manifest)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: extractedApp.deletingLastPathComponent().deletingLastPathComponent())
        }
        guard case let .readyToInstall(readyManifest, appPath) = updater.state else {
            XCTFail("Expected .readyToInstall after valid SHA-256 verification, got \(updater.state)")
            return
        }
        XCTAssertEqual(readyManifest, manifest)
        XCTAssertEqual(appPath, extractedApp.path)
        let extractedMarker = try String(contentsOf: extractedApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)
        XCTAssertEqual(extractedMarker, "1.5.1")
    }

    // MARK: - 4. Aborted Stream & Task Cancellation Clean Retry

    func testAbortedStreamAndTaskCancellationCleanRetry() async throws {
        let workDir = try makeTempDir()
        let srcDir = workDir.appendingPathComponent("src", isDirectory: true)
        let targetDir = workDir.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let targetApp = try makeDummyApp(at: targetDir, version: "1.4.1", payloadBytes: 4_096)
        let newApp = try makeDummyApp(at: srcDir, version: "1.6.0", payloadBytes: 256_000)
        let zipURL = workDir.appendingPathComponent("retry.zip")
        try zipBundle(appURL: newApp, to: zipURL)
        let zipData = try Data(contentsOf: zipURL)
        let sha = try AppUpdaterService.sha256Hex(of: zipURL)

        let server = try await StreamingLoopbackUpdateServer()
        defer { server.stop() }

        let manifest = AppcastManifest(
            version: "1.6.0",
            build: 15,
            notesMarkdown: "- Retry recovery check",
            downloadUrl: "\(server.baseURL)/retry.zip",
            sha256: sha,
            sizeBytes: UInt64(zipData.count)
        )
        server.setRoute("/appcast.json", behavior: .json(try JSONEncoder().encode(manifest)))
        // Attempt 1 aborts mid-stream after 3 chunks; Attempt 2 succeeds cleanly
        server.enqueueRoute("/retry.zip", behaviors: [
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 25, abortAfterChunks: 3),
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 15, abortAfterChunks: nil)
        ])

        let defaults = try makeIsolatedDefaults()
        let updater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp }
        )

        // Attempt 1: mid-stream drop fails cleanly and releases single-flight lock
        await updater.checkForUpdates(userInitiated: true)
        await updater.downloadAndInstallUpdate(autoRelaunch: false)
        guard case .failed = updater.state else {
            XCTFail("Expected .failed state after mid-stream TCP abort, got \(updater.state)")
            return
        }
        XCTAssertFalse(updater.isOperationActive)

        // Attempt 2: clean retry re-checks and completes install
        await updater.checkForUpdates(userInitiated: true)
        XCTAssertEqual(updater.state, .available(manifest))
        await updater.downloadAndInstallUpdate(autoRelaunch: false)

        let swapped = await waitUntil(timeout: 3.0) {
            (try? String(contentsOf: targetApp.appendingPathComponent("Contents/version.txt"), encoding: .utf8)) == "1.6.0"
        }
        XCTAssertTrue(swapped, "Clean retry after mid-stream abort must install 1.6.0")
        XCTAssertEqual(server.hitCount(for: "/retry.zip"), 2)

        // Part B: Verify Swift Task cancellation during slow download aborts promptly (< 1.5s vs 4s stream)
        let targetApp2 = try makeDummyApp(at: workDir.appendingPathComponent("target2", isDirectory: true), version: "1.4.1", payloadBytes: 4_096)
        try FileManager.default.createDirectory(at: workDir.appendingPathComponent("target2", isDirectory: true), withIntermediateDirectories: true)
        let updater2 = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp2 }
        )
        server.enqueueRoute("/retry.zip", behaviors: [
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 250, abortAfterChunks: nil),
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 10, abortAfterChunks: nil)
        ])

        let dlTask = Task { @MainActor in
            try await updater2.downloadAndVerify(manifest)
        }
        let started = await waitUntil(timeout: 2.0) {
            if case let .downloading(p) = updater2.state { return p > 0 }
            return false
        }
        XCTAssertTrue(started)

        let cancelStart = Date()
        dlTask.cancel()
        do {
            _ = try await dlTask.value
            XCTFail("Expected cancelled downloadAndVerify task to throw")
        } catch {
            let elapsed = Date().timeIntervalSince(cancelStart)
            XCTAssertLessThan(elapsed, 1.5, "Cancelled download should abort promptly instead of waiting for full 4s stream (elapsed=\(elapsed)s)")
        }

        // Clean retry after cancellation succeeds
        let retriedApp = try await updater2.downloadAndVerify(manifest)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: retriedApp.deletingLastPathComponent().deletingLastPathComponent())
        }
        if case .readyToInstall = updater2.state {
            // ok
        } else {
            XCTFail("Expected .readyToInstall on clean retry after cancellation, got \(updater2.state)")
        }

        // Part C: AppUpdaterService.cancelUpdate() during downloadAndInstallUpdate resets to .available and allows clean retry
        let target3Dir = workDir.appendingPathComponent("target3", isDirectory: true)
        try FileManager.default.createDirectory(at: target3Dir, withIntermediateDirectories: true)
        let targetApp3 = try makeDummyApp(at: target3Dir, version: "1.4.1", payloadBytes: 4_096)
        let updater3 = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            urlSession: URLSession(configuration: .ephemeral),
            userDefaults: defaults,
            targetAppURLProvider: { targetApp3 }
        )
        server.enqueueRoute("/retry.zip", behaviors: [
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 250, abortAfterChunks: nil),
            .stream(data: zipData, chunkSize: 16_384, chunkDelayMs: 10, abortAfterChunks: nil)
        ])

        await updater3.checkForUpdates(userInitiated: true)
        XCTAssertEqual(updater3.state, .available(manifest))

        let installTask = Task { @MainActor in
            await updater3.downloadAndInstallUpdate(autoRelaunch: false)
        }
        let dlStarted = await waitUntil(timeout: 2.0) {
            if case let .downloading(p) = updater3.state { return p > 0 }
            return false
        }
        XCTAssertTrue(dlStarted)

        let cancel3Start = Date()
        updater3.cancelUpdate()
        await installTask.value
        let cancel3Elapsed = Date().timeIntervalSince(cancel3Start)
        XCTAssertLessThan(cancel3Elapsed, 1.5, "cancelUpdate() must abort download promptly")
        XCTAssertEqual(updater3.state, .available(manifest), "cancelUpdate() should return state to .available(manifest)")
        XCTAssertFalse(updater3.isOperationActive)

        // Clean retry after cancelUpdate()
        await updater3.downloadAndInstallUpdate(autoRelaunch: false)
        let swapped3 = await waitUntil(timeout: 3.0) {
            (try? String(contentsOf: targetApp3.appendingPathComponent("Contents/version.txt"), encoding: .utf8)) == "1.6.0"
        }
        XCTAssertTrue(swapped3, "Clean retry after cancelUpdate() must install 1.6.0")
    }
}
