import Foundation

// MARK: - Onboarding Discovery & Detection Models

public struct DiscoveredEmailAccount: Identifiable, Equatable, Hashable, Sendable {
    public var id: String { email.lowercased() }
    public let email: String
    public let provider: ProviderKind
    public let displayName: String
    public let sourceLabel: String
    public let alreadyConnected: Bool

    public init(
        email: String,
        provider: ProviderKind,
        displayName: String,
        sourceLabel: String,
        alreadyConnected: Bool
    ) {
        self.email = email
        self.provider = provider
        self.displayName = displayName
        self.sourceLabel = sourceLabel
        self.alreadyConnected = alreadyConnected
    }
}

public struct ProviderDetectionResult: Equatable, Hashable, Sendable {
    public let provider: ProviderKind
    public let brandName: String
    public let imap: ServerEndpoint?
    public let smtp: ServerEndpoint?
    public let isRecognizedDomain: Bool

    public init(
        provider: ProviderKind,
        brandName: String,
        imap: ServerEndpoint?,
        smtp: ServerEndpoint?,
        isRecognizedDomain: Bool
    ) {
        self.provider = provider
        self.brandName = brandName
        self.imap = imap
        self.smtp = smtp
        self.isRecognizedDomain = isRecognizedDomain
    }
}

public struct ProviderSetupGuide: Equatable, Sendable {
    public let provider: ProviderKind
    public let title: String
    public let steps: [String]
    public let helpURL: URL?
    public let helpButtonTitle: String
    public let passwordPlaceholder: String

    public static func guide(for provider: ProviderKind, brandName: String? = nil) -> ProviderSetupGuide {
        switch provider {
        case .gmail:
            return ProviderSetupGuide(
                provider: .gmail,
                title: "Gmail 应用专用密码 · 3 步快速接入",
                steps: [
                    "点击下方按钮前往 Google 账号安全页（需开启两步验证）",
                    "生成「应用专用密码」，复制生成的 16 位字符密码",
                    "切回 AetherMail 一键填入，立即开始全量与增量收信"
                ],
                helpURL: URL(string: "https://myaccount.google.com/apppasswords"),
                helpButtonTitle: "打开 Google 应用密码页 ↗",
                passwordPlaceholder: "粘贴 16 位 Google 应用专用密码（支持自动去空格）"
            )
        case .outlook:
            return ProviderSetupGuide(
                provider: .outlook,
                title: "Outlook / Hotmail · 3 步快速接入",
                steps: [
                    "点击下方按钮进入 Microsoft 账号安全设置页面",
                    "在「安全 -> 应用密码」中新建应用密码并复制（或使用下方高级 OAuth2 登录）",
                    "切回 AetherMail 一键填入即可自动配置 IMAP / SMTP 收发"
                ],
                helpURL: URL(string: "https://account.live.com/proofs/manage/additional"),
                helpButtonTitle: "打开 Microsoft 安全设置页 ↗",
                passwordPlaceholder: "粘贴 Microsoft 应用密码（或邮箱密码）"
            )
        case .qq:
            return ProviderSetupGuide(
                provider: .qq,
                title: "QQ / Foxmail 邮箱 · 3 步快速接入",
                steps: [
                    "点击下方按钮打开 QQ 邮箱网页版 →「设置」→「账号与安全」",
                    "开启「POP3/IMAP/SMTP/Exchange/CardDAV 服务」并生成 16 位授权码",
                    "复制授权码后切回 AetherMail，支持剪贴板自动识别并一键填入"
                ],
                helpURL: URL(string: "https://mail.qq.com"),
                helpButtonTitle: "打开 QQ 邮箱网页设置 ↗",
                passwordPlaceholder: "粘贴 16 位 QQ 邮箱 IMAP 授权码（非 QQ 登录密码）"
            )
        case .netease163:
            let label = brandName ?? "网易 163 / 126"
            return ProviderSetupGuide(
                provider: .netease163,
                title: "\(label) · 3 步快速接入",
                steps: [
                    "点击下方按钮登录网易邮箱网页版 →「设置」→「POP3/SMTP/IMAP」",
                    "开启「IMAP/SMTP 服务」并新增客户端授权密码（复制 16 位授权码）",
                    "切回 AetherMail 一键填入（已内置网易 IMAP ID 身份声明，告别 Unsafe Login）"
                ],
                helpURL: URL(string: "https://mail.163.com"),
                helpButtonTitle: "打开网易邮箱设置页 ↗",
                passwordPlaceholder: "粘贴网易邮箱客户端授权密码"
            )
        case .icloud:
            return ProviderSetupGuide(
                provider: .icloud,
                title: "iCloud 邮箱 · 3 步快速接入",
                steps: [
                    "点击下方按钮前往 Apple 账户管理页 →「登录与安全」",
                    "点击「App 专用密码」生成 XXXX-XXXX-XXXX-XXXX 密码并复制",
                    "切回 AetherMail 一键填入即可自动连接 imap.mail.me.com"
                ],
                helpURL: URL(string: "https://account.apple.com/account/manage"),
                helpButtonTitle: "打开 Apple 账户管理页 ↗",
                passwordPlaceholder: "粘贴 Apple App 专用密码 (xxxx-xxxx-xxxx-xxxx)"
            )
        case .customImap:
            let label = brandName ?? "企业邮 / 自定义 IMAP"
            return ProviderSetupGuide(
                provider: .customImap,
                title: "\(label) · 自动探测接入",
                steps: [
                    "已根据邮箱域名自动推测 IMAP (993) 与 SMTP (465) 服务器地址",
                    "输入邮箱密码或企业邮专用客户端密码",
                    "如企业邮端口或域名不同，可在下方展开「高级选项」微调"
                ],
                helpURL: nil,
                helpButtonTitle: "",
                passwordPlaceholder: "输入邮箱密码或客户端授权码"
            )
        }
    }
}

// MARK: - Domain & Provider Detection

public enum EmailProviderDetector {
    public static func extractDomain(from email: String) -> String? {
        let trimmed = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let parts = trimmed.split(separator: "@", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2,
              !parts[0].isEmpty,
              !parts[1].isEmpty,
              parts[1].contains("."),
              !parts[1].hasPrefix("."),
              !parts[1].hasSuffix(".") else {
            return nil
        }
        return String(parts[1])
    }

    public static func isValidEmail(_ email: String) -> Bool {
        extractDomain(from: email) != nil && !email.contains(" ")
    }

    public static func detect(email: String) -> ProviderDetectionResult {
        guard let domain = extractDomain(from: email) else {
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "企业邮 / IMAP",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: false
            )
        }

        switch domain {
        case "gmail.com", "googlemail.com":
            return ProviderDetectionResult(
                provider: .gmail,
                brandName: "Gmail",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: true
            )
        case "outlook.com", "hotmail.com", "live.com", "msn.com", "outlook.cn", "live.cn":
            return ProviderDetectionResult(
                provider: .outlook,
                brandName: "Outlook / 365",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: true
            )
        case "qq.com", "foxmail.com", "vip.qq.com":
            return ProviderDetectionResult(
                provider: .qq,
                brandName: "QQ 邮箱",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: true
            )
        case "163.com", "vip.163.com":
            return ProviderDetectionResult(
                provider: .netease163,
                brandName: "网易 163 邮箱",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: true
            )
        case "126.com", "vip.126.com":
            return ProviderDetectionResult(
                provider: .netease163,
                brandName: "网易 126 邮箱",
                imap: ServerEndpoint(host: "imap.126.com", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.126.com", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "yeah.net":
            return ProviderDetectionResult(
                provider: .netease163,
                brandName: "网易 Yeah 邮箱",
                imap: ServerEndpoint(host: "imap.yeah.net", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.yeah.net", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "icloud.com", "me.com", "mac.com":
            return ProviderDetectionResult(
                provider: .icloud,
                brandName: "iCloud 邮箱",
                imap: nil,
                smtp: nil,
                isRecognizedDomain: true
            )
        case "aliyun.com":
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "阿里邮箱",
                imap: ServerEndpoint(host: "imap.aliyun.com", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.aliyun.com", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "sina.com", "sina.cn":
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "新浪邮箱",
                imap: ServerEndpoint(host: "imap.sina.com", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.sina.com", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "feishu.cn", "larksuite.com":
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "飞书邮箱",
                imap: ServerEndpoint(host: "imap.feishu.cn", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.feishu.cn", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "exmail.qq.com":
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "腾讯企业邮",
                imap: ServerEndpoint(host: "imap.exmail.qq.com", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.exmail.qq.com", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        case "fastmail.com", "fastmail.fm":
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "Fastmail",
                imap: ServerEndpoint(host: "imap.fastmail.com", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.fastmail.com", port: 465, tls: .implicitTls),
                isRecognizedDomain: true
            )
        default:
            return ProviderDetectionResult(
                provider: .customImap,
                brandName: "企业邮 / IMAP",
                imap: ServerEndpoint(host: "imap.\(domain)", port: 993, tls: .implicitTls),
                smtp: ServerEndpoint(host: "smtp.\(domain)", port: 465, tls: .implicitTls),
                isRecognizedDomain: false
            )
        }
    }
}

// MARK: - Local Read-Only Email Address Discovery

public struct LocalMailDiscoveryService: Sendable {
    public let homeDirectory: URL

    public init(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.homeDirectory = homeDirectory
    }

    public func discoverAccounts(existingEmails: [String] = []) -> [DiscoveredEmailAccount] {
        let connectedSet = Set(existingEmails.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var seen: [String: (email: String, source: String)] = [:]

        func record(_ rawEmail: String, source: String) {
            let clean = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>\"',;"))
            let lower = clean.lowercased()
            guard Self.isUsablePersonalEmail(lower) else { return }
            if seen[lower] == nil {
                seen[lower] = (clean, source)
            }
        }

        for candidate in scanGitConfig() {
            record(candidate, source: "本机 Git 配置")
        }
        for candidate in scanMobileMeAccounts() {
            record(candidate, source: "本机 Apple / iCloud")
        }
        for candidate in scanAppleMailAccounts() {
            record(candidate, source: "本机 Apple Mail")
        }
        for candidate in scanThunderbirdPrefs() {
            record(candidate, source: "本机 Thunderbird")
        }
        for candidate in scanSshPublicKeys() {
            record(candidate, source: "本机 SSH 密钥")
        }

        let results = seen.values.map { item -> DiscoveredEmailAccount in
            let detection = EmailProviderDetector.detect(email: item.email)
            return DiscoveredEmailAccount(
                email: item.email,
                provider: detection.provider,
                displayName: detection.brandName,
                sourceLabel: item.source,
                alreadyConnected: connectedSet.contains(item.email.lowercased())
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.alreadyConnected != rhs.alreadyConnected {
                return !lhs.alreadyConnected
            }
            return lhs.email.localizedCaseInsensitiveCompare(rhs.email) == .orderedAscending
        }
    }

    private func scanGitConfig() -> [String] {
        let url = homeDirectory.appendingPathComponent(".gitconfig")
        guard let content = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return Self.extractEmailsFromGitConfig(content)
    }

    private func scanMobileMeAccounts() -> [String] {
        let url = homeDirectory.appendingPathComponent("Library/Preferences/MobileMeAccounts.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let accounts = plist["Accounts"] as? [[String: Any]] else {
            return []
        }
        return accounts.compactMap { $0["AccountID"] as? String }
    }

    private func scanAppleMailAccounts() -> [String] {
        let mailDir = homeDirectory.appendingPathComponent("Library/Mail", isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: mailDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [String] = []
        for entry in entries where entry.lastPathComponent.hasPrefix("V") {
            let plistURL = entry.appendingPathComponent("MailData/Accounts.plist")
            guard let data = try? Data(contentsOf: plistURL),
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii) else {
                continue
            }
            found.append(contentsOf: Self.extractEmails(from: text))
        }
        return found
    }

    private func scanThunderbirdPrefs() -> [String] {
        let profilesDir = homeDirectory.appendingPathComponent("Library/Application Support/Thunderbird/Profiles", isDirectory: true)
        guard let profiles = try? FileManager.default.contentsOfDirectory(
            at: profilesDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [String] = []
        for profile in profiles {
            let prefsURL = profile.appendingPathComponent("prefs.js")
            guard let content = try? String(contentsOf: prefsURL, encoding: .utf8) else { continue }
            for line in content.components(separatedBy: .newlines) where line.contains("useremail") {
                found.append(contentsOf: Self.extractEmails(from: line))
            }
        }
        return found
    }

    private func scanSshPublicKeys() -> [String] {
        let sshDir = homeDirectory.appendingPathComponent(".ssh", isDirectory: true)
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: sshDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var found: [String] = []
        for file in files where file.pathExtension == "pub" {
            guard let content = try? String(contentsOf: file, encoding: .utf8) else { continue }
            found.append(contentsOf: Self.extractEmails(from: content))
        }
        return found
    }

    public static func extractEmailsFromGitConfig(_ content: String) -> [String] {
        var out: [String] = []
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), !line.hasPrefix(";") else { continue }
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "email" || key == "user.email" else { continue }
            let value = parts[1].trimmingCharacters(in: .whitespaces)
            out.append(contentsOf: extractEmails(from: value))
        }
        return out
    }

    public static func extractEmails(from text: String) -> [String] {
        let pattern = #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, range: nsRange).compactMap { match in
            Range(match.range, in: text).map { String(text[$0]) }
        }
    }

    private static func isUsablePersonalEmail(_ lower: String) -> Bool {
        guard let domain = EmailProviderDetector.extractDomain(from: lower),
              EmailProviderDetector.isValidEmail(lower) else {
            return false
        }
        let blockedPrefixes = ["noreply", "no-reply", "donotreply", "mailer-daemon"]
        if blockedPrefixes.contains(where: { lower.hasPrefix($0) }) { return false }
        let blockedDomains = ["localhost", "example.com", "example.org", "users.noreply.github.com"]
        if blockedDomains.contains(domain) { return false }
        let blockedTlds = [".local", ".localhost", ".localdomain", ".invalid", ".lan", ".home", ".internal", ".arpa"]
        if blockedTlds.contains(where: { domain.hasSuffix($0) }) { return false }
        return true
    }
}

// MARK: - Clipboard Authorization Code Detector

public enum ClipboardCodeDetector {
    public static func normalizeAppPassword(_ raw: String, provider: ProviderKind) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .gmail, .icloud:
            return trimmed.filter { !$0.isWhitespace }
        case .qq, .netease163, .outlook, .customImap:
            return trimmed
        }
    }

    public static func detectAppPasswordCandidate(from clipboardText: String?, provider: ProviderKind) -> String? {
        guard let raw = clipboardText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              raw.count <= 32,
              !raw.contains("\n"),
              !raw.contains("\r"),
              !raw.contains("://"),
              !raw.contains("@") else {
            return nil
        }

        let compact = raw.filter { !$0.isWhitespace }
        switch provider {
        case .gmail:
            let tokens = raw.split(separator: " ")
            let isSpacedQuad = tokens.count == 4 && tokens.allSatisfy { $0.count == 4 && $0.allSatisfy(\.isASCII) }
            if (compact.count == 16 && compact.allSatisfy(\.isLetter) && !raw.contains(" ")) || isSpacedQuad {
                return compact
            }
            return nil
        case .icloud:
            let groups = raw.split(separator: "-", omittingEmptySubsequences: false)
            if groups.count == 4 && groups.allSatisfy({ $0.count == 4 && $0.allSatisfy({ $0.isLetter || $0.isNumber }) }) {
                return raw
            }
            return nil
        case .qq, .netease163:
            if compact.count == 16 && !raw.contains(" ") && compact.allSatisfy({ $0.isLetter || $0.isNumber }) {
                return compact
            }
            return nil
        case .outlook:
            if compact.count >= 12 && compact.count <= 24 && !raw.contains(" ") && compact.allSatisfy(\.isASCII) {
                return compact
            }
            return nil
        case .customImap:
            return nil
        }
    }
}

// MARK: - Human-Readable Error Translation

public enum FriendlyErrorTranslator {
    public static func translate(_ error: Error, provider: ProviderKind = .customImap) -> (summary: String, hint: String) {
        if let kcErr = error as? KeychainError {
            return (kcErr.errorDescription ?? "macOS 钥匙串读写失败", "请重新输入授权码或检查系统钥匙串访问权限。")
        }
        if let oauthErr = error as? OAuthLoopbackError {
            return (oauthErr.errorDescription ?? "浏览器 OAuth2 授权失败", "请重试浏览器授权，或改用「授权码 / 应用密码」接入。")
        }
        if case let CoreClientError.rpcError(rpc) = error, rpc.code == .authError {
            return authFailureDiagnosis(for: provider, detail: rpc.message)
        }
        if let urlErr = error as? URLError {
            if urlErr.code == .timedOut {
                if provider == .gmail {
                    return ("连接 Google 服务器超时", "请确认系统代理或网络可访问 imap.gmail.com:993，或稍后再试。")
                }
                return ("连接邮箱服务器超时", "请检查网络连接、系统代理或端口设置后重试。")
            }
            if urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost {
                return ("当前网络连接不可用", "请检查 Wi-Fi / 以太网连接后重试。")
            }
        }

        let raw = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()

        if lower.contains("取消") || lower.contains("cancel") {
            return ("已取消操作", "可随时重试，或展开「高级选项」改用应用专用密码。")
        }
        if lower.contains("timeout") || lower.contains("timed out") || lower.contains("超时") {
            if provider == .gmail {
                return ("连接 Google 服务器超时", "请确认系统代理或网络可访问 imap.gmail.com:993，或稍后再试。")
            }
            return ("连接邮箱服务器超时", "请检查网络连接、防火墙或端口配置是否正确。")
        }
        if lower.contains("auth") || lower.contains("login") || lower.contains("credential") || lower.contains("535") || lower.contains("invalid") || lower.contains("认证") || lower.contains("授权") || lower.contains("webalert") {
            return authFailureDiagnosis(for: provider, detail: raw)
        }
        if lower.contains("tls") || lower.contains("certificate") || lower.contains("ssl") || lower.contains("connection refused") || lower.contains("dns") || lower.contains("tcp connect") {
            return ("无法连接到邮箱服务器：\(raw)", "请展开「高级选项」检查 IMAP/SMTP 服务器地址、端口（常见 993/465/587）和加密模式。")
        }

        return ("操作未能完成：\(raw)", "请检查网络状态、账号凭据或服务器配置后重试。")
    }

    private static func authFailureDiagnosis(for provider: ProviderKind, detail: String) -> (summary: String, hint: String) {
        switch provider {
        case .qq:
            return ("QQ 邮箱授权验证失败", "请确认填写的是「16 位 IMAP 授权码」而非 QQ 登录密码，并在 QQ 邮箱网页设置中开启了 IMAP/SMTP 服务。（\(detail)）")
        case .netease163:
            return ("网易邮箱授权验证失败", "请确认已在网易网页设置中开启「IMAP/SMTP 服务」并填写新生成的客户端授权密码。（\(detail)）")
        case .gmail:
            return ("Gmail 登录认证失败", "请确认已生成 Google 16 位「应用专用密码」且开启了两步验证/IMAP（建议直接点击“一键填入”避免空格问题）。（\(detail)）")
        case .outlook:
            return ("Outlook 认证失败", "请确认应用密码有效且账号未禁用 IMAP；如为 Microsoft 365 组织邮箱，建议使用浏览器 OAuth2 登录。（\(detail)）")
        case .icloud:
            return ("iCloud 登录认证失败", "请确认填写的是 Apple 账户生成的「App 专用密码」(xxxx-xxxx-xxxx-xxxx)，而非 Apple ID 主密码。（\(detail)）")
        case .customImap:
            return ("邮箱账号或密码验证失败", "请核对完整邮箱地址、密码以及「高级选项」中的 IMAP/SMTP 主机与端口。（\(detail)）")
        }
    }
}

// MARK: - Optional Saved OAuth2 Client IDs & User Profile Lookup

public final class OAuthClientIdStore: @unchecked Sendable {
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func clientId(for provider: ProviderKind) -> String {
        defaults.string(forKey: key(for: provider)) ?? ""
    }

    public func saveClientId(_ clientId: String, for provider: ProviderKind) {
        let trimmed = clientId.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            defaults.removeObject(forKey: key(for: provider))
        } else {
            defaults.set(trimmed, forKey: key(for: provider))
        }
    }

    private func key(for provider: ProviderKind) -> String {
        "AetherMail.OAuthClientId.\(provider.rawValue)"
    }
}

public struct OAuthUserProfile: Equatable, Sendable {
    public let email: String
    public let displayName: String?
    public let pictureURL: String?

    public init(email: String, displayName: String?, pictureURL: String? = nil) {
        self.email = email
        self.displayName = displayName
        self.pictureURL = pictureURL
    }
}

public enum OAuthProfileFetcher {
    public static func fetchUserInfo(
        accessToken: String,
        provider: ProviderKind,
        session: URLSession = .shared
    ) async -> OAuthUserProfile? {
        let endpoint: String
        switch provider {
        case .gmail:
            endpoint = "https://www.googleapis.com/oauth2/v2/userinfo"
        case .outlook:
            endpoint = "https://graph.microsoft.com/v1.0/me"
        default:
            return nil
        }

        guard let url = URL(string: endpoint) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 15
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else {
            return nil
        }
        return parseUserInfo(data: data, provider: provider)
    }

    public static func parseUserInfo(data: Data, provider: ProviderKind) -> OAuthUserProfile? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        switch provider {
        case .gmail:
            guard let email = (json["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !email.isEmpty else {
                return nil
            }
            let name = (json["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let picture = (json["picture"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OAuthUserProfile(
                email: email,
                displayName: name?.isEmpty == false ? name : nil,
                pictureURL: picture?.isEmpty == false ? picture : nil
            )
        case .outlook:
            let email = ((json["mail"] as? String) ?? (json["userPrincipalName"] as? String))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let email, !email.isEmpty else { return nil }
            let name = (json["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return OAuthUserProfile(email: email, displayName: name?.isEmpty == false ? name : nil)
        default:
            return nil
        }
    }
}
