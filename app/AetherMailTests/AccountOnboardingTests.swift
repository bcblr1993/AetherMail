import Foundation
import XCTest
@testable import AetherMail

final class AccountOnboardingTests: XCTestCase {
    func testEmailProviderDetectorRecognizesMajorAndChineseDomains() {
        XCTAssertEqual(EmailProviderDetector.detect(email: "alex@gmail.com").provider, .gmail)
        XCTAssertEqual(EmailProviderDetector.detect(email: "ALEX@googlemail.com").brandName, "Gmail")

        let outlook = EmailProviderDetector.detect(email: "user@hotmail.com")
        XCTAssertEqual(outlook.provider, .outlook)
        XCTAssertTrue(outlook.isRecognizedDomain)

        XCTAssertEqual(EmailProviderDetector.detect(email: "12345@foxmail.com").provider, .qq)
        XCTAssertEqual(EmailProviderDetector.detect(email: "12345@vip.qq.com").brandName, "QQ 邮箱")

        let n126 = EmailProviderDetector.detect(email: "user@126.com")
        XCTAssertEqual(n126.provider, .netease163)
        XCTAssertEqual(n126.imap?.host, "imap.126.com")
        XCTAssertEqual(n126.smtp?.host, "smtp.126.com")

        let yeah = EmailProviderDetector.detect(email: "user@yeah.net")
        XCTAssertEqual(yeah.provider, .netease163)
        XCTAssertEqual(yeah.imap?.host, "imap.yeah.net")

        XCTAssertEqual(EmailProviderDetector.detect(email: "user@me.com").provider, .icloud)

        let aliyun = EmailProviderDetector.detect(email: "hr@aliyun.com")
        XCTAssertEqual(aliyun.provider, .customImap)
        XCTAssertEqual(aliyun.brandName, "阿里邮箱")
        XCTAssertEqual(aliyun.imap?.host, "imap.aliyun.com")

        let feishu = EmailProviderDetector.detect(email: "dev@feishu.cn")
        XCTAssertEqual(feishu.brandName, "飞书邮箱")
        XCTAssertEqual(feishu.imap?.host, "imap.feishu.cn")

        let exmail = EmailProviderDetector.detect(email: "ceo@exmail.qq.com")
        XCTAssertEqual(exmail.brandName, "腾讯企业邮")

        let unknown = EmailProviderDetector.detect(email: "alice@acme-corp.io")
        XCTAssertEqual(unknown.provider, .customImap)
        XCTAssertFalse(unknown.isRecognizedDomain)
        XCTAssertEqual(unknown.imap?.host, "imap.acme-corp.io")
        XCTAssertEqual(unknown.smtp?.host, "smtp.acme-corp.io")
    }

    func testLocalMailDiscoveryServiceFindsDeduplicatesAndMarksConnected() throws {
        let tmpHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-discovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpHome) }

        let gitconfig = """
        [user]
            name = Alex
            email = alex@gmail.com
        # comment email = ignored@example.com
        """
        try gitconfig.write(to: tmpHome.appendingPathComponent(".gitconfig"), atomically: true, encoding: .utf8)

        let prefsDir = tmpHome.appendingPathComponent("Library/Preferences", isDirectory: true)
        try FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true)
        let mobileMePlist: [String: Any] = [
            "Accounts": [
                ["AccountID": "alex@icloud.com"],
                ["AccountID": "noreply@github.com"]
            ]
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: mobileMePlist, format: .xml, options: 0)
        try plistData.write(to: prefsDir.appendingPathComponent("MobileMeAccounts.plist"))

        let tbDir = tmpHome.appendingPathComponent("Library/Application Support/Thunderbird/Profiles/default", isDirectory: true)
        try FileManager.default.createDirectory(at: tbDir, withIntermediateDirectories: true)
        let prefsJs = """
        user_pref("mail.identity.id1.useremail", "123456@qq.com");
        user_pref("mail.identity.id2.useremail", "ALEX@GMAIL.COM");
        """
        try prefsJs.write(to: tbDir.appendingPathComponent("prefs.js"), atomically: true, encoding: .utf8)

        let sshDir = tmpHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        try """
        ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITest work@outlook.com
        ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAILocal user@my-macbook.local
        """.write(to: sshDir.appendingPathComponent("id_ed25519.pub"), atomically: true, encoding: .utf8)

        let service = LocalMailDiscoveryService(homeDirectory: tmpHome)
        let found = service.discoverAccounts(existingEmails: ["alex@icloud.com"])

        XCTAssertEqual(found.count, 4)
        XCTAssertFalse(found.contains { $0.email.lowercased().contains("noreply") })
        XCTAssertFalse(found.contains { $0.email.lowercased().contains("example.com") })
        XCTAssertFalse(found.contains { $0.email.lowercased().hasSuffix(".local") })

        let gmail = found.first { $0.email == "alex@gmail.com" }
        XCTAssertEqual(gmail?.provider, .gmail)
        XCTAssertEqual(gmail?.sourceLabel, "本机 Git 配置")
        XCTAssertEqual(gmail?.alreadyConnected, false)

        let icloud = found.first { $0.email == "alex@icloud.com" }
        XCTAssertEqual(icloud?.alreadyConnected, true)
        XCTAssertEqual(found.last?.email, "alex@icloud.com")

        XCTAssertEqual(found.first { $0.email == "123456@qq.com" }?.provider, .qq)
        XCTAssertEqual(found.first { $0.email == "work@outlook.com" }?.provider, .outlook)
    }

    func testClipboardCodeDetectorAcceptsValidCodesAndRejectsNoise() {
        XCTAssertEqual(
            ClipboardCodeDetector.detectAppPasswordCandidate(from: "abcd efgh ijkl mnop", provider: .gmail),
            "abcdefghijklmnop"
        )
        XCTAssertEqual(
            ClipboardCodeDetector.detectAppPasswordCandidate(from: "x9k2mPqR7vBn3LzQ", provider: .qq),
            "x9k2mPqR7vBn3LzQ"
        )
        XCTAssertEqual(
            ClipboardCodeDetector.detectAppPasswordCandidate(from: "ab12-cd34-ef56-gh78", provider: .icloud),
            "ab12-cd34-ef56-gh78"
        )

        XCTAssertNil(ClipboardCodeDetector.detectAppPasswordCandidate(from: "https://mail.qq.com", provider: .qq))
        XCTAssertNil(ClipboardCodeDetector.detectAppPasswordCandidate(from: "user@qq.com", provider: .qq))
        XCTAssertNil(ClipboardCodeDetector.detectAppPasswordCandidate(from: "short", provider: .qq))
        XCTAssertNil(ClipboardCodeDetector.detectAppPasswordCandidate(from: "line1\nline2", provider: .gmail))
    }

    func testFriendlyErrorTranslatorProvidesChineseActionableHints() {
        let authErr = NSError(domain: "AetherMail", code: 535, userInfo: [NSLocalizedDescriptionKey: "535 Authentication failed"])
        let qqDiag = FriendlyErrorTranslator.translate(authErr, provider: .qq)
        XCTAssertTrue(qqDiag.summary.contains("QQ 邮箱"))
        XCTAssertTrue(qqDiag.hint.contains("16 位 IMAP 授权码"))

        let timeoutErr = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [NSLocalizedDescriptionKey: "Request timed out"])
        let gmailTimeout = FriendlyErrorTranslator.translate(timeoutErr, provider: .gmail)
        XCTAssertTrue(gmailTimeout.summary.contains("Google"))
        XCTAssertTrue(gmailTimeout.hint.contains("代理"))

        let cancelDiag = FriendlyErrorTranslator.translate(OAuthLoopbackError.cancelled, provider: .outlook)
        XCTAssertTrue(cancelDiag.summary.contains("取消"))
    }

    func testCoreClientErrorLocalizedDescriptionAndRpcAuthTranslation() {
        let rpcErr = CoreClientError.rpcError(RpcError(code: .authError, message: "IMAP authentication failed", retryable: false))
        XCTAssertEqual(rpcErr.localizedDescription, "IMAP authentication failed")
        XCTAssertFalse(rpcErr.localizedDescription.contains("CoreClientError error"))

        let gmailDiag = FriendlyErrorTranslator.translate(rpcErr, provider: .gmail)
        XCTAssertTrue(gmailDiag.summary.contains("Gmail"))
        XCTAssertTrue(gmailDiag.hint.contains("IMAP authentication failed"))
    }

    func testOAuthProfileFetcherAndClientIdStore() throws {
        let googleJSON = Data(#"{"email":"alex@gmail.com","name":"Alex Chen"}"#.utf8)
        let googleProfile = OAuthProfileFetcher.parseUserInfo(data: googleJSON, provider: .gmail)
        XCTAssertEqual(googleProfile, OAuthUserProfile(email: "alex@gmail.com", displayName: "Alex Chen"))

        let msJSON = Data(#"{"mail":null,"userPrincipalName":"work@outlook.com","displayName":"YanNan"}"#.utf8)
        let msProfile = OAuthProfileFetcher.parseUserInfo(data: msJSON, provider: .outlook)
        XCTAssertEqual(msProfile, OAuthUserProfile(email: "work@outlook.com", displayName: "YanNan"))

        let suiteName = "AetherMailOnboardingTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { UserDefaults.standard.removePersistentDomain(forName: suiteName) }

        let store = OAuthClientIdStore(defaults: defaults)
        XCTAssertEqual(store.clientId(for: .gmail), "")
        store.saveClientId("  my-client-123.apps.googleusercontent.com  ", for: .gmail)
        XCTAssertEqual(store.clientId(for: .gmail), "my-client-123.apps.googleusercontent.com")
        store.saveClientId("   ", for: .gmail)
        XCTAssertEqual(store.clientId(for: .gmail), "")
    }

    func testAccountAvatarURLAndOAuthPictureAndFaviconIgnored() async throws {
        let qqAcc = AccountConfig(
            id: "acc-qq-avatar",
            email: "609937647@qq.com",
            displayName: "QQ",
            provider: .qq,
            authKind: .appPassword
        )
        XCTAssertEqual(
            AccountAvatarService.avatarURL(for: qqAcc)?.absoluteString,
            "https://q1.qlogo.cn/g?b=qq&nk=609937647&s=100"
        )

        let gmailAcc = AccountConfig(
            id: "acc-gmail-avatar",
            email: "alex@gmail.com",
            displayName: "Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce
        )
        let customPic = URL(string: "https://lh3.googleusercontent.com/a/custom")!
        XCTAssertEqual(
            AccountAvatarService.avatarURL(for: gmailAcc, customAvatarURL: customPic),
            customPic
        )
        let gravatar = try XCTUnwrap(AccountAvatarService.avatarURL(for: gmailAcc))
        XCTAssertTrue(gravatar.absoluteString.contains("www.gravatar.com/avatar/"))
        XCTAssertTrue(gravatar.absoluteString.contains("d=404"))

        let googleJSON = Data(#"{"email":"alex@gmail.com","name":"Alex","picture":"https://lh3.googleusercontent.com/a/test-pic"}"#.utf8)
        let profile = OAuthProfileFetcher.parseUserInfo(data: googleJSON, provider: .gmail)
        XCTAssertEqual(
            profile,
            OAuthUserProfile(email: "alex@gmail.com", displayName: "Alex", pictureURL: "https://lh3.googleusercontent.com/a/test-pic")
        )

        let server = try await OAuthLoopbackServer()
        defer { server.cancel() }
        let waitTask = Task {
            try await server.waitForCallback(timeoutSeconds: 10)
        }

        let faviconURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/favicon.ico"))
        let (_, faviconResp) = try await URLSession.shared.data(from: faviconURL)
        let faviconHttp = try XCTUnwrap(faviconResp as? HTTPURLResponse)
        XCTAssertEqual(faviconHttp.statusCode, 404)

        let callbackURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(server.port)/callback?code=abc123&state=xyz"))
        let (_, callbackResp) = try await URLSession.shared.data(from: callbackURL)
        let callbackHttp = try XCTUnwrap(callbackResp as? HTTPURLResponse)
        XCTAssertEqual(callbackHttp.statusCode, 200)

        let callbackResult = try await waitTask.value
        XCTAssertEqual(callbackResult, OAuthCallbackResult(code: "abc123", state: "xyz"))
    }
}
