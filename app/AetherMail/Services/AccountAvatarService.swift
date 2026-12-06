import AppKit
import CryptoKit
import Foundation
import Observation
import SwiftUI

/// Resolves, fetches, caches, and persists per-account avatars (Google OAuth picture, QQ qlogo, Gravatar, fallback monogram).
@MainActor
@Observable
public final class AccountAvatarService {
    private var memoryCache: [String: NSImage] = [:]
    private var attemptedKeys: Set<String> = []
    private let session: URLSession
    private let defaults: UserDefaults
    private let diskCacheDir: URL

    public init(
        session: URLSession = .shared,
        defaults: UserDefaults = .standard,
        cacheDirectory: URL? = nil
    ) {
        self.session = session
        self.defaults = defaults
        let baseCache = cacheDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = baseCache.appendingPathComponent("AetherMail/avatars", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.diskCacheDir = dir
    }

    public func saveCustomAvatarURL(_ urlString: String?, forAccountId accountId: String) {
        let trimmed = urlString?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let key = "AetherMail.AvatarURL.\(accountId)"
        if trimmed.isEmpty {
            defaults.removeObject(forKey: key)
        } else {
            defaults.set(trimmed, forKey: key)
        }
    }

    public func customAvatarURL(forAccountId accountId: String) -> URL? {
        guard let raw = defaults.string(forKey: "AetherMail.AvatarURL.\(accountId)")?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return URL(string: raw)
    }

    nonisolated public static func avatarURL(for account: AccountConfig, customAvatarURL: URL? = nil) -> URL? {
        if let customAvatarURL {
            return customAvatarURL
        }
        let email = account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let atIdx = email.firstIndex(of: "@") else { return nil }
        let local = String(email[..<atIdx])
        let domain = String(email[email.index(after: atIdx)...])

        // QQ Mail numeric account -> official QQ avatar endpoint
        if (domain == "qq.com" || domain == "vip.qq.com" || domain == "foxmail.com"),
           !local.isEmpty,
           local.allSatisfy(\.isNumber) {
            return URL(string: "https://q1.qlogo.cn/g?b=qq&nk=\(local)&s=100")
        }

        // Gravatar lookup (d=404 returns HTTP 404 when none configured so we fall back cleanly to default monogram)
        let digest = Insecure.MD5.hash(data: Data(email.utf8))
        let md5Hex = digest.map { String(format: "%02x", $0) }.joined()
        return URL(string: "https://www.gravatar.com/avatar/\(md5Hex)?s=96&d=404")
    }

    public func cachedImage(for account: AccountConfig) -> NSImage? {
        memoryCache[account.id]
    }

    public func removeAvatarCache(forAccountId accountId: String) {
        memoryCache.removeValue(forKey: accountId)
        attemptedKeys.remove(accountId)
        defaults.removeObject(forKey: "AetherMail.AvatarURL.\(accountId)")
        if let files = try? FileManager.default.contentsOfDirectory(at: diskCacheDir, includingPropertiesForKeys: nil) {
            let prefix = "\(accountId)-"
            for url in files where url.lastPathComponent.hasPrefix(prefix) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    public func loadAvatarIfNeeded(for account: AccountConfig) async {
        let key = account.id
        if memoryCache[key] != nil || attemptedKeys.contains(key) {
            return
        }
        let diskURL = diskFileURL(for: account)
        if let data = try? Data(contentsOf: diskURL),
           let diskImg = NSImage(data: data) {
            memoryCache[key] = diskImg
            return
        }
        attemptedKeys.insert(key)

        guard let url = Self.avatarURL(for: account, customAvatarURL: customAvatarURL(forAccountId: account.id)) else {
            return
        }
        var req = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
        req.setValue("AetherMail", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              !data.isEmpty,
              let image = NSImage(data: data) else {
            return
        }
        memoryCache[key] = image
        try? data.write(to: diskURL, options: .atomic)
    }

    private func diskFileURL(for account: AccountConfig) -> URL {
        let hash = SHA256.hash(data: Data(account.email.lowercased().utf8))
        let hex = hash.prefix(12).map { String(format: "%02x", $0) }.joined()
        return diskCacheDir.appendingPathComponent("\(account.id)-\(hex).img")
    }
}

struct AccountAvatarView: View {
    let account: AccountConfig
    let size: CGFloat
    let avatarService: AccountAvatarService

    var body: some View {
        Group {
            if let image = avatarService.cachedImage(for: account) {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(account.provider.badgeColor.opacity(0.65), lineWidth: 1.5))
            } else {
                ZStack {
                    Circle()
                        .fill(account.provider.badgeColor)
                        .frame(width: size, height: size)
                    Text(defaultMonogram)
                        .font(.system(size: max(9, size * 0.44), weight: .bold))
                        .foregroundStyle(.white)
                }
            }
        }
        .task(id: "\(account.id)-\(account.email)") {
            await avatarService.loadAvatarIfNeeded(for: account)
        }
    }

    private var defaultMonogram: String {
        let base = (account.displayName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? account.email
        return base.first.map { String($0).uppercased() } ?? "A"
    }
}
