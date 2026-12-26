import AppKit
import CryptoKit
import Foundation
import Observation

// MARK: - Semantic Version & Manifest Models

public struct SemVer: Comparable, Equatable, Sendable {
    public let major: Int
    public let minor: Int
    public let patch: Int
    public let preRelease: String?

    public init(major: Int, minor: Int, patch: Int, preRelease: String? = nil) {
        self.major = major
        self.minor = minor
        self.patch = patch
        self.preRelease = preRelease
    }

    public init?(parsing raw: String) {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let splitPre = trimmed.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = String(splitPre[0])
        let pre = splitPre.count > 1 && !splitPre[1].isEmpty ? String(splitPre[1]) : nil
        let rawParts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard !rawParts.isEmpty else { return nil }
        var ints: [Int] = []
        for part in rawParts {
            guard let val = Int(part), val >= 0 else { return nil }
            ints.append(val)
        }
        self.major = ints[0]
        self.minor = ints.count > 1 ? ints[1] : 0
        self.patch = ints.count > 2 ? ints[2] : 0
        self.preRelease = pre
    }

    public static func < (lhs: SemVer, rhs: SemVer) -> Bool {
        if lhs.major != rhs.major { return lhs.major < rhs.major }
        if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
        if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
        switch (lhs.preRelease, rhs.preRelease) {
        case (nil, nil): return false
        case (_?, nil): return true
        case (nil, _?): return false
        case let (l?, r?): return l < r
        }
    }
}

public struct AppcastManifest: Codable, Equatable, Sendable {
    public let version: String
    public let build: Int?
    public let releaseDate: String?
    public let notesMarkdown: String
    public let downloadUrl: String
    public let sha256: String
    public let sizeBytes: UInt64?
    public let minMacos: String?

    enum CodingKeys: String, CodingKey {
        case version, build, sha256
        case releaseDate = "release_date"
        case notesMarkdown = "notes_markdown"
        case downloadUrl = "download_url"
        case sizeBytes = "size_bytes"
        case minMacos = "min_macos"
    }

    private enum FallbackCamelKeys: String, CodingKey {
        case releaseDate, notesMarkdown, downloadUrl, sizeBytes, minMacos
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let alt = try decoder.container(keyedBy: FallbackCamelKeys.self)
        self.version = try c.decode(String.self, forKey: .version)
        self.build = try c.decodeIfPresent(Int.self, forKey: .build)
        self.releaseDate = try c.decodeIfPresent(String.self, forKey: .releaseDate)
            ?? (try alt.decodeIfPresent(String.self, forKey: .releaseDate))
        self.notesMarkdown = try c.decodeIfPresent(String.self, forKey: .notesMarkdown)
            ?? (try alt.decodeIfPresent(String.self, forKey: .notesMarkdown))
            ?? ""
        if let snakeURL = try c.decodeIfPresent(String.self, forKey: .downloadUrl) {
            self.downloadUrl = snakeURL
        } else {
            self.downloadUrl = try alt.decode(String.self, forKey: .downloadUrl)
        }
        self.sha256 = try c.decode(String.self, forKey: .sha256)
        self.sizeBytes = try c.decodeIfPresent(UInt64.self, forKey: .sizeBytes)
            ?? (try alt.decodeIfPresent(UInt64.self, forKey: .sizeBytes))
        self.minMacos = try c.decodeIfPresent(String.self, forKey: .minMacos)
            ?? (try alt.decodeIfPresent(String.self, forKey: .minMacos))
    }

    public init(
        version: String,
        build: Int? = nil,
        releaseDate: String? = nil,
        notesMarkdown: String,
        downloadUrl: String,
        sha256: String,
        sizeBytes: UInt64? = nil,
        minMacos: String? = nil
    ) {
        self.version = version
        self.build = build
        self.releaseDate = releaseDate
        self.notesMarkdown = notesMarkdown
        self.downloadUrl = downloadUrl
        self.sha256 = sha256
        self.sizeBytes = sizeBytes
        self.minMacos = minMacos
    }
}

private struct GitHubReleasePayload: Decodable {
    struct Asset: Decodable {
        let name: String
        let browserDownloadUrl: String
        let size: UInt64?

        enum CodingKeys: String, CodingKey {
            case name, size
            case browserDownloadUrl = "browser_download_url"
        }
    }

    let tagName: String
    let publishedAt: String?
    let body: String?
    let assets: [Asset]

    enum CodingKeys: String, CodingKey {
        case body, assets
        case tagName = "tag_name"
        case publishedAt = "published_at"
    }
}

public enum UpdateState: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case available(AppcastManifest)
    case downloading(progress: Double)
    case verifying
    case readyToInstall(AppcastManifest, appPath: String)
    case installing
    case failed(String)
}

public enum UpdaterError: Error, LocalizedError, Equatable, Sendable {
    case invalidFeedURL
    case networkFailure(String)
    case invalidManifest(String)
    case checksumMismatch(expected: String, actual: String)
    case archiveExtractionFailed(String)
    case codeSignVerificationFailed(String)
    case readOnlyInstallVolume(String)
    case installFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidFeedURL:
            return "更新源地址无效"
        case let .networkFailure(msg):
            return "检查/下载更新失败：\(msg)"
        case let .invalidManifest(msg):
            return "更新清单解析失败：\(msg)"
        case let .checksumMismatch(expected, actual):
            return "SHA-256 校验失败（预期 \(expected.prefix(12))…，实际 \(actual.prefix(12))…）"
        case let .archiveExtractionFailed(msg):
            return "解压更新包失败：\(msg)"
        case let .codeSignVerificationFailed(msg):
            return "更新包代码签名校验失败：\(msg)"
        case let .readOnlyInstallVolume(path):
            return "当前正从只读镜像（\(path)）运行，请先将 AetherMail.app 拖入「应用程序」后再执行在线更新。"
        case let .installFailed(msg):
            return "安装更新失败：\(msg)"
        }
    }
}

@MainActor
@Observable
public final class AppUpdaterService {
    public static let defaultFeedURL = "https://github.com/bcblr1993/AetherMail/releases/latest/download/appcast.json"
    public static let defaultGitHubFallbackURL = "https://api.github.com/repos/bcblr1993/AetherMail/releases/latest"
    public static let defaultExpectedTeamID = "5984KQD4D7"

    private static let feedURLKey = "AetherMail.UpdateFeedURL"
    private static let autoCheckKey = "AetherMail.AutoCheckUpdatesOnLaunch"

    public var state: UpdateState = .idle
    public var isPresented: Bool = false
    public var lastCheckedAt: Date?
    public var feedURLString: String {
        didSet { userDefaults.set(feedURLString, forKey: Self.feedURLKey) }
    }
    public var autoCheckOnLaunch: Bool {
        didSet { userDefaults.set(autoCheckOnLaunch, forKey: Self.autoCheckKey) }
    }

    public let currentVersion: String
    public let currentBuild: Int
    public let expectedTeamID: String
    public var requireCodeSign: Bool

    private let urlSession: URLSession
    private let userDefaults: UserDefaults
    private let targetAppURLProvider: @Sendable () -> URL
    private let githubFallbackURLString: String
    private var isCheckInFlight = false
    private var activeInstallTask: Task<Void, Never>?
    private var activeDownloadWorkDir: URL?
    public private(set) var lastAvailableManifest: AppcastManifest?

    public var isOperationActive: Bool {
        switch state {
        case .checking, .downloading, .verifying, .installing:
            return true
        default:
            return false
        }
    }

    public init(
        currentVersion: String? = nil,
        currentBuild: Int? = nil,
        feedURL: String? = nil,
        githubFallbackURL: String? = nil,
        expectedTeamID: String? = nil,
        requireCodeSign: Bool = true,
        urlSession: URLSession = .shared,
        userDefaults: UserDefaults = .standard,
        targetAppURLProvider: @escaping @Sendable () -> URL = { Bundle.main.bundleURL }
    ) {
        let info = Bundle.main.infoDictionary
        self.currentVersion = currentVersion
            ?? (info?["CFBundleShortVersionString"] as? String)
            ?? "1.5.0"
        self.currentBuild = currentBuild
            ?? Int((info?["CFBundleVersion"] as? String) ?? "9")
            ?? 9
        self.expectedTeamID = expectedTeamID
            ?? (info?["AetherMailExpectedTeamID"] as? String)
            ?? Self.defaultExpectedTeamID
        self.requireCodeSign = requireCodeSign
        self.urlSession = urlSession
        self.userDefaults = userDefaults
        self.targetAppURLProvider = targetAppURLProvider
        self.githubFallbackURLString = githubFallbackURL
            ?? (info?["AetherMailGitHubReleasesURL"] as? String)
            ?? Self.defaultGitHubFallbackURL

        let defaultFeed = feedURL
            ?? (info?["AetherMailUpdateFeedURL"] as? String)
            ?? Self.defaultFeedURL
        self.feedURLString = userDefaults.string(forKey: Self.feedURLKey) ?? defaultFeed
        if userDefaults.object(forKey: Self.autoCheckKey) != nil {
            self.autoCheckOnLaunch = userDefaults.bool(forKey: Self.autoCheckKey)
        } else {
            self.autoCheckOnLaunch = true
        }
    }

    public static func isNewer(manifest: AppcastManifest, currentVersion: String, currentBuild: Int) -> Bool {
        guard let remoteSemVer = SemVer(parsing: manifest.version),
              let localSemVer = SemVer(parsing: currentVersion) else {
            return false
        }
        if remoteSemVer != localSemVer {
            return remoteSemVer > localSemVer
        }
        if let remoteBuild = manifest.build {
            return remoteBuild > currentBuild
        }
        return false
    }

    public func checkForUpdates(userInitiated: Bool) async {
        // Never interrupt an active download/verification/install or run duplicate checks.
        if activeInstallTask != nil {
            if userInitiated {
                isPresented = true
            }
            return
        }
        switch state {
        case .downloading, .verifying, .readyToInstall, .installing:
            if userInitiated {
                isPresented = true
            }
            return
        case .checking:
            if userInitiated {
                isPresented = true
            }
            return
        default:
            break
        }
        guard !isCheckInFlight else {
            if userInitiated {
                isPresented = true
            }
            return
        }

        isCheckInFlight = true
        defer { isCheckInFlight = false }
        state = .checking
        if userInitiated {
            isPresented = true
        }

        do {
            let manifest = try await fetchLatestManifest()
            lastCheckedAt = Date()
            if Self.isNewer(manifest: manifest, currentVersion: currentVersion, currentBuild: currentBuild) {
                lastAvailableManifest = manifest
                state = .available(manifest)
                isPresented = true
            } else {
                lastAvailableManifest = nil
                state = .upToDate(currentVersion: currentVersion)
            }
        } catch {
            if error is CancellationError {
                state = lastAvailableManifest.map { .available($0) } ?? .idle
            } else {
                state = .failed(error.localizedDescription)
            }
        }
    }

    public func fetchLatestManifest() async throws -> AppcastManifest {
        guard let feedURL = URL(string: feedURLString.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = feedURL.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw UpdaterError.invalidFeedURL
        }

        do {
            return try await fetchAppcast(from: feedURL)
        } catch {
            // If primary appcast.json failed and user is using the default GitHub feed, try GitHub Releases API fallback
            if feedURLString == Self.defaultFeedURL,
               let apiURL = URL(string: githubFallbackURLString) {
                return try await fetchGitHubReleaseFallback(from: apiURL)
            }
            throw error
        }
    }

    private func fetchAppcast(from url: URL) async throws -> AppcastManifest {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("AetherMail/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await urlSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdaterError.networkFailure("HTTP \(http.statusCode)")
        }
        do {
            return try JSONDecoder().decode(AppcastManifest.self, from: data)
        } catch {
            throw UpdaterError.invalidManifest(error.localizedDescription)
        }
    }

    private func fetchGitHubReleaseFallback(from apiURL: URL) async throws -> AppcastManifest {
        var req = URLRequest(url: apiURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("AetherMail/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await urlSession.data(for: req)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw UpdaterError.networkFailure("GitHub API HTTP \(http.statusCode)")
        }
        let release: GitHubReleasePayload
        do {
            release = try JSONDecoder().decode(GitHubReleasePayload.self, from: data)
        } catch {
            throw UpdaterError.invalidManifest(error.localizedDescription)
        }

        if let appcastAsset = release.assets.first(where: { $0.name == "appcast.json" }),
           let appcastURL = URL(string: appcastAsset.browserDownloadUrl) {
            return try await fetchAppcast(from: appcastURL)
        }

        guard let pkgAsset = release.assets.first(where: { $0.name.hasSuffix("arm64.zip") })
            ?? release.assets.first(where: { $0.name.hasSuffix("arm64.dmg") }) else {
            throw UpdaterError.invalidManifest("GitHub Release 中未找到适用于 arm64 的安装包")
        }

        var sha = ""
        if let sumsAsset = release.assets.first(where: { $0.name == "SHA256SUMS.txt" }),
           let sumsURL = URL(string: sumsAsset.browserDownloadUrl),
           let (sumsData, _) = try? await urlSession.data(from: sumsURL),
           let sumsText = String(data: sumsData, encoding: .utf8) {
            for line in sumsText.split(separator: "\n") {
                if line.contains(pkgAsset.name) {
                    sha = line.split(separator: " ").first.map(String.init) ?? ""
                    break
                }
            }
        }
        guard !sha.isEmpty else {
            throw UpdaterError.invalidManifest("缺少 SHA256SUMS.txt 校验摘要")
        }

        let ver = release.tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        return AppcastManifest(
            version: ver,
            build: nil,
            releaseDate: release.publishedAt,
            notesMarkdown: release.body ?? "",
            downloadUrl: pkgAsset.browserDownloadUrl,
            sha256: sha,
            sizeBytes: pkgAsset.size,
            minMacos: "15.0"
        )
    }

    public func downloadAndVerify(_ manifest: AppcastManifest) async throws -> URL {
        guard let downloadURL = URL(string: manifest.downloadUrl) else {
            throw UpdaterError.invalidManifest("无效的下载地址：\(manifest.downloadUrl)")
        }

        let targetApp = targetAppURLProvider()
        if targetApp.path.hasPrefix("/Volumes/") || targetApp.path.contains("/AppTranslocation/") {
            throw UpdaterError.readOnlyInstallVolume(targetApp.path)
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
        activeDownloadWorkDir = workDir
        lastAvailableManifest = manifest

        let ext = downloadURL.pathExtension.lowercased() == "dmg" ? "dmg" : "zip"
        let archiveURL = workDir.appendingPathComponent("AetherMail-update.\(ext)")

        do {
            try Task.checkCancellation()
            state = .downloading(progress: 0.0)
            try await downloadFile(from: downloadURL, to: archiveURL, expectedBytes: manifest.sizeBytes)
            try Task.checkCancellation()

            state = .verifying
            let actualSha = try Self.sha256Hex(of: archiveURL)
            let expectedSha = manifest.sha256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard actualSha == expectedSha else {
                throw UpdaterError.checksumMismatch(expected: expectedSha, actual: actualSha)
            }

            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

            let extractedAppURL: URL
            if ext == "zip" {
                extractedAppURL = try await Self.extractZipAndLocateApp(archiveURL: archiveURL, into: extractDir)
            } else {
                extractedAppURL = try await Self.extractDmgAndLocateApp(dmgURL: archiveURL, into: extractDir)
            }

            if requireCodeSign {
                try await Self.verifyCodeSignature(appURL: extractedAppURL, expectedTeamID: expectedTeamID)
            }

            state = .readyToInstall(manifest, appPath: extractedAppURL.path)
            return extractedAppURL
        } catch {
            try? FileManager.default.removeItem(at: workDir)
            if activeDownloadWorkDir == workDir {
                activeDownloadWorkDir = nil
            }
            throw error
        }
    }

    public func cancelUpdate() {
        activeInstallTask?.cancel()
        activeInstallTask = nil
        if let dir = activeDownloadWorkDir {
            try? FileManager.default.removeItem(at: dir)
            activeDownloadWorkDir = nil
        }
        state = lastAvailableManifest.map { .available($0) } ?? .idle
    }

    public func downloadAndInstallUpdate(autoRelaunch: Bool = true) async {
        // Strict single-flight guard: only one download/install task may run at any time.
        if let active = activeInstallTask {
            isPresented = true
            await active.value
            return
        }
        switch state {
        case .downloading, .verifying, .installing:
            isPresented = true
            return
        case let .readyToInstall(m, path):
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.installExtractedApp(at: URL(fileURLWithPath: path), manifest: m, autoRelaunch: autoRelaunch)
            }
            activeInstallTask = task
            await task.value
            activeInstallTask = nil
            return
        case let .available(manifest):
            lastAvailableManifest = manifest
            let task = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    let extractedApp = try await self.downloadAndVerify(manifest)
                    try Task.checkCancellation()
                    await self.installExtractedApp(at: extractedApp, manifest: manifest, autoRelaunch: autoRelaunch)
                } catch is CancellationError {
                    self.state = self.lastAvailableManifest.map { .available($0) } ?? .idle
                } catch {
                    self.state = .failed(error.localizedDescription)
                }
            }
            activeInstallTask = task
            await task.value
            activeInstallTask = nil
        case .failed:
            if let manifest = lastAvailableManifest {
                state = .available(manifest)
                await downloadAndInstallUpdate(autoRelaunch: autoRelaunch)
            }
            return
        default:
            return
        }
    }

    public func installExtractedApp(at extractedAppURL: URL, manifest: AppcastManifest, autoRelaunch: Bool = true) async {
        let targetApp = targetAppURLProvider()
        if targetApp.path.hasPrefix("/Volumes/") || targetApp.path.contains("/AppTranslocation/") {
            cleanupActiveWorkDir()
            state = .failed(UpdaterError.readOnlyInstallVolume(targetApp.path).localizedDescription)
            return
        }
        guard targetApp.pathExtension == "app" else {
            cleanupActiveWorkDir()
            state = .failed(UpdaterError.installFailed("当前未以 .app 包形态运行（\(targetApp.path)）").localizedDescription)
            return
        }

        state = .installing
        do {
            try Self.launchAtomicSwapScript(
                newAppURL: extractedAppURL,
                targetAppURL: targetApp,
                waitPID: autoRelaunch ? ProcessInfo.processInfo.processIdentifier : 0,
                relaunch: autoRelaunch
            )
            activeDownloadWorkDir = nil
            if autoRelaunch {
                try? await Task.sleep(nanoseconds: 200_000_000)
                NSApplication.shared.terminate(nil)
            }
        } catch {
            cleanupActiveWorkDir()
            state = .failed(error.localizedDescription)
        }
    }

    private func cleanupActiveWorkDir() {
        if let dir = activeDownloadWorkDir {
            try? FileManager.default.removeItem(at: dir)
            activeDownloadWorkDir = nil
        }
    }

    private func downloadFile(from url: URL, to destination: URL, expectedBytes: UInt64?) async throws {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        req.setValue("AetherMail/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (tempURL, response) = try await OffMainThreadDownloader.download(
            request: req,
            session: urlSession,
            expectedBytes: expectedBytes
        ) { [weak self] progress in
            Task { @MainActor [weak self] in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(progress: progress)
            }
        }

        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: tempURL)
            throw UpdaterError.networkFailure("下载返回 HTTP \(http.statusCode)")
        }
        try? FileManager.default.removeItem(at: destination)
        do {
            try FileManager.default.moveItem(at: tempURL, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw error
        }
        state = .downloading(progress: 1.0)
    }

    public static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func extractZipAndLocateApp(archiveURL: URL, into extractDir: URL) async throws -> URL {
        let res = try await runProcess("/usr/bin/ditto", arguments: ["-x", "-k", archiveURL.path, extractDir.path])
        guard res.exitCode == 0 else {
            throw UpdaterError.archiveExtractionFailed(res.stderr)
        }
        return try locateAppBundle(in: extractDir)
    }

    public static func extractDmgAndLocateApp(dmgURL: URL, into extractDir: URL) async throws -> URL {
        let mountDir = extractDir.appendingPathComponent("mount", isDirectory: true)
        try FileManager.default.createDirectory(at: mountDir, withIntermediateDirectories: true)
        let attach = try await runProcess("/usr/bin/hdiutil", arguments: [
            "attach", dmgURL.path, "-nobrowse", "-readonly", "-mountpoint", mountDir.path
        ])
        guard attach.exitCode == 0 else {
            throw UpdaterError.archiveExtractionFailed("挂载 DMG 失败：\(attach.stderr)")
        }
        defer {
            let detach = Process()
            detach.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
            detach.arguments = ["detach", mountDir.path, "-force"]
            try? detach.run()
            detach.waitUntilExit()
        }

        let mountedApp = try locateAppBundle(in: mountDir)
        let copiedApp = extractDir.appendingPathComponent(mountedApp.lastPathComponent)
        let copyRes = try await runProcess("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
        guard copyRes.exitCode == 0 else {
            throw UpdaterError.archiveExtractionFailed("复制应用失败：\(copyRes.stderr)")
        }
        return copiedApp
    }

    private static func locateAppBundle(in root: URL) throws -> URL {
        let items = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        if let direct = items.first(where: { $0.pathExtension == "app" }) {
            return direct
        }
        if let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "app" {
                return url
            }
        }
        throw UpdaterError.archiveExtractionFailed("更新包中未找到 .app 文件")
    }

    public static func verifyCodeSignature(appURL: URL, expectedTeamID: String) async throws {
        let trimmedTeamID = expectedTeamID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTeamID.isEmpty else {
            throw UpdaterError.codeSignVerificationFailed("缺少预期的 TeamIdentifier 配置")
        }
        let verify = try await runProcess("/usr/bin/codesign", arguments: [
            "--verify", "--deep", "--strict", "--verbose=2", appURL.path
        ])
        guard verify.exitCode == 0 else {
            throw UpdaterError.codeSignVerificationFailed(verify.stderr)
        }
        let info = try await runProcess("/usr/bin/codesign", arguments: ["-dv", "--verbose=4", appURL.path])
        let combined = info.stdout + "\n" + info.stderr
        let hasExactTeam = combined
            .split(whereSeparator: \.isNewline)
            .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == "TeamIdentifier=\(trimmedTeamID)" }
        guard hasExactTeam else {
            throw UpdaterError.codeSignVerificationFailed("TeamIdentifier 与预期（\(trimmedTeamID)）不匹配")
        }
    }

    public static func clearPendingUpdateMarker() {
        let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let marker = supportDir.appendingPathComponent("AetherMail/.update_pending.json")
        if let data = try? Data(contentsOf: marker),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: String],
           let backupPath = json["backup_path"],
           FileManager.default.fileExists(atPath: backupPath) {
            try? FileManager.default.removeItem(atPath: backupPath)
        }
        try? FileManager.default.removeItem(at: marker)
    }

    public static func launchAtomicSwapScript(
        newAppURL: URL,
        targetAppURL: URL,
        waitPID: Int32,
        relaunch: Bool
    ) throws {
        let workRoot = resolveUpdateWorkRoot(from: newAppURL)
        let scriptURL = workRoot.appendingPathComponent("apply_update.sh")
        let backupURL = targetAppURL.deletingLastPathComponent()
            .appendingPathComponent(".\(targetAppURL.lastPathComponent).backup-\(UUID().uuidString.prefix(6))")
        let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let markerDir = supportDir.appendingPathComponent("AetherMail", isDirectory: true)
        try? FileManager.default.createDirectory(at: markerDir, withIntermediateDirectories: true)
        let pendingMarker = markerDir.appendingPathComponent(".update_pending.json")

        let markerPayload = try JSONSerialization.data(withJSONObject: [
            "target_path": targetAppURL.path,
            "backup_path": backupURL.path
        ])
        try markerPayload.write(to: pendingMarker, options: .atomic)

        let waitSnippet = waitPID > 0
            ? """
              while kill -0 \(waitPID) 2>/dev/null; do
                sleep 0.2
              done
              """
            : ""
        let relaunchSnippet = relaunch
            ? """
              open -n "$TARGET_APP" &
              OPEN_OK=0
              for _ in $(seq 1 25); do
                if [ ! -e "$PENDING_MARKER" ]; then
                  OPEN_OK=1
                  break
                fi
                sleep 0.6
              done
              if [ "$OPEN_OK" -ne 1 ] && ! pgrep -f "$TARGET_APP/Contents/MacOS/AetherMail" >/dev/null 2>&1; then
                if [ -e "$BACKUP_APP" ]; then
                  rm -rf "$TARGET_APP"
                  mv "$BACKUP_APP" "$TARGET_APP"
                  rm -f "$PENDING_MARKER"
                  open -n "$TARGET_APP"
                fi
              else
                rm -rf "$BACKUP_APP"
                rm -f "$PENDING_MARKER"
              fi
              """
            : "rm -rf \"$BACKUP_APP\"; rm -f \"$PENDING_MARKER\""

        let script = """
        #!/bin/sh
        set -eu
        NEW_APP=\(shellQuoted(newAppURL.path))
        TARGET_APP=\(shellQuoted(targetAppURL.path))
        BACKUP_APP=\(shellQuoted(backupURL.path))
        WORK_ROOT=\(shellQuoted(workRoot.path))
        PENDING_MARKER=\(shellQuoted(pendingMarker.path))

        \(waitSnippet)

        rm -rf "$BACKUP_APP"
        if [ -e "$TARGET_APP" ]; then
          mv "$TARGET_APP" "$BACKUP_APP"
        fi
        if /usr/bin/ditto "$NEW_APP" "$TARGET_APP"; then
          rm -rf "$WORK_ROOT"
          \(relaunchSnippet)
        else
          rm -rf "$TARGET_APP"
          if [ -e "$BACKUP_APP" ]; then
            mv "$BACKUP_APP" "$TARGET_APP"
          fi
          rm -f "$PENDING_MARKER"
          exit 1
        fi
        """
        try script.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = [scriptURL.path]
        proc.standardInput = nil
        proc.standardOutput = nil
        proc.standardError = nil
        try proc.run()
    }

    private static func resolveUpdateWorkRoot(from extractedAppURL: URL) -> URL {
        var cursor = extractedAppURL.deletingLastPathComponent()
        while cursor.path != "/" {
            if cursor.lastPathComponent.hasPrefix("aethermail-update-") {
                return cursor
            }
            cursor.deleteLastPathComponent()
        }
        return extractedAppURL.deletingLastPathComponent().deletingLastPathComponent()
    }

    private static func shellQuoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runProcess(_ path: String, arguments: [String]) async throws -> (exitCode: Int32, stdout: String, stderr: String) {
        try await Task.detached(priority: .userInitiated) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: path)
            proc.arguments = arguments
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            try proc.run()
            proc.waitUntilExit()
            let out = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return (proc.terminationStatus, out, err)
        }.value
    }
}

private final class OffMainThreadDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let expectedBytes: Int64
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<(URL, URLResponse), Error>?
    private var lastReportTime: TimeInterval = 0
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var isCancelled = false

    private init(expectedBytes: Int64, onProgress: @escaping @Sendable (Double) -> Void) {
        self.expectedBytes = expectedBytes
        self.onProgress = onProgress
        super.init()
    }

    static func download(
        request: URLRequest,
        session: URLSession,
        expectedBytes: UInt64?,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> (URL, URLResponse) {
        // Custom ephemeral/mock protocol configs passed in tests use URLSessionConfiguration from caller session.
        let fallbackTotal = expectedBytes.map { Int64($0) } ?? -1
        let delegate = OffMainThreadDownloader(expectedBytes: fallbackTotal, onProgress: onProgress)
        let cfg = session.configuration
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        let dlSession = URLSession(configuration: cfg, delegate: delegate, delegateQueue: queue)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                delegate.lock.lock()
                if delegate.isCancelled || Task.isCancelled {
                    delegate.lock.unlock()
                    dlSession.invalidateAndCancel()
                    cont.resume(throwing: CancellationError())
                    return
                }
                delegate.session = dlSession
                delegate.continuation = cont
                let task = dlSession.downloadTask(with: request)
                delegate.downloadTask = task
                delegate.lock.unlock()
                task.resume()
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    func cancel() {
        lock.lock()
        if isCancelled {
            lock.unlock()
            return
        }
        isCancelled = true
        let cont = continuation
        continuation = nil
        let task = downloadTask
        downloadTask = nil
        let activeSession = session
        session = nil
        lock.unlock()

        task?.cancel()
        activeSession?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        guard total > 0 else { return }
        let now = Date().timeIntervalSinceReferenceDate
        if now - lastReportTime >= 0.08 || totalBytesWritten >= total {
            lastReportTime = now
            onProgress(min(1.0, Double(totalBytesWritten) / Double(total)))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        lock.lock()
        guard !isCancelled, let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        let activeSession = self.session
        self.session = nil
        self.downloadTask = nil
        lock.unlock()

        let dest = FileManager.default.temporaryDirectory.appendingPathComponent("aethermail-dl-\(UUID().uuidString)")
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            let resp = downloadTask.response ?? URLResponse(
                url: downloadTask.originalRequest?.url ?? dest,
                mimeType: nil,
                expectedContentLength: -1,
                textEncodingName: nil
            )
            cont.resume(returning: (dest, resp))
        } catch {
            cont.resume(throwing: error)
        }
        activeSession?.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        lock.lock()
        guard let cont = continuation else {
            lock.unlock()
            return
        }
        continuation = nil
        let activeSession = self.session
        self.session = nil
        self.downloadTask = nil
        let cancelled = isCancelled || (error as NSError).code == NSURLErrorCancelled
        lock.unlock()

        cont.resume(throwing: cancelled ? CancellationError() : error)
        activeSession?.finishTasksAndInvalidate()
    }
}
