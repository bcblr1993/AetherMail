import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import AetherMail

final class HTMLSanitizerAndKeychainTests: XCTestCase {
    func testHTMLSanitizerStripsScriptsEventHandlersAndDangerousSchemes() {
        let sanitizer = HTMLSanitizer()
        let maliciousHTML = """
        <html>
          <head><script>alert('xss')</script></head>
          <body>
            <p style="color: expression(alert(1))">Hello <b>AetherMail</b></p>
            <img src="cid:logo-1" onerror="fetch('https://evil.test')" width="120" height="40" />
            <a href="javascript:alert(1)">Click</a>
            <a href="https://github.com">GitHub</a>
            <iframe srcdoc="<script>top.location='https://evil.test'</script>"></iframe>
          </body>
        </html>
        """

        let result = sanitizer.sanitize(maliciousHTML, blockRemoteImages: false)

        XCTAssertFalse(result.html.lowercased().contains("<script"), "Script tags must be stripped")
        XCTAssertFalse(result.html.lowercased().contains("onerror="), "Inline event handlers must be stripped")
        XCTAssertFalse(result.html.lowercased().contains("javascript:"), "javascript: URIs must be stripped")
        XCTAssertFalse(result.html.lowercased().contains("<iframe"), "iframe tags must be stripped")
        XCTAssertFalse(result.html.lowercased().contains("expression("), "CSS expression() must be stripped")
        XCTAssertGreaterThanOrEqual(result.strippedScriptsCount, 1)
        XCTAssertTrue(result.html.contains("cid:logo-1"), "Legitimate inline CID images must remain")
        XCTAssertTrue(result.html.contains("https://github.com"), "Safe HTTPS links must remain")
    }

    func testHTMLSanitizerCountsAndStripsTrackingPixelsAndBlocksRemoteImages() {
        let sanitizer = HTMLSanitizer()
        let htmlWithTrackers = """
        <div>
          <img src="https://open.track.example/pixel.gif" width="1" height="1" />
          <img src="https://beacon.example/o.png" style="display:none" />
          <img src="https://cdn.example.com/banner.jpg" width="600" height="200" />
          <img src="cid:inline-chart" width="400" height="300" />
        </div>
        """

        let resultAllowRemote = sanitizer.sanitize(htmlWithTrackers, blockRemoteImages: false)
        XCTAssertEqual(resultAllowRemote.trackingPixelsStripped, 2)
        XCTAssertEqual(resultAllowRemote.remoteImagesBlocked, 0)
        XCTAssertFalse(resultAllowRemote.html.contains("open.track.example"))
        XCTAssertFalse(resultAllowRemote.html.contains("beacon.example"))
        XCTAssertTrue(resultAllowRemote.html.contains("cdn.example.com/banner.jpg"))
        XCTAssertTrue(resultAllowRemote.html.contains("cid:inline-chart"))

        let resultBlockRemote = sanitizer.sanitize(htmlWithTrackers, blockRemoteImages: true)
        XCTAssertEqual(resultBlockRemote.trackingPixelsStripped, 2)
        XCTAssertEqual(resultBlockRemote.remoteImagesBlocked, 1)
        XCTAssertFalse(resultBlockRemote.html.contains("cdn.example.com/banner.jpg"))
        XCTAssertTrue(resultBlockRemote.html.contains("cid:inline-chart"))
    }

    func testWKWebViewNavigationPolicyDispositions() {
        let sanitizer = HTMLSanitizer()

        XCTAssertEqual(sanitizer.navigationDisposition(for: URL(string: "about:blank")), .allowInline)
        XCTAssertEqual(sanitizer.navigationDisposition(for: URL(string: "cid:attachment-1")), .allowInline)

        let httpsURL = URL(string: "https://aethermail.dev/docs")!
        XCTAssertEqual(sanitizer.navigationDisposition(for: httpsURL), .openExternally(httpsURL))

        XCTAssertEqual(sanitizer.navigationDisposition(for: URL(string: "javascript:alert(1)")), .block)
        XCTAssertEqual(sanitizer.navigationDisposition(for: URL(string: "file:///etc/passwd")), .block)
    }

    func testKeychainSaveLoadDeleteRoundtripWithDedicatedTestService() throws {
        // Dedicated test-scoped service identifier so user's real keychain stays completely clean
        let testService = "com.aethermail.tests.\(UUID().uuidString)"
        let store = KeychainStore(service: testService)
        let oauthAccount = "test-oauth-\(UUID().uuidString)"
        let passwordAccount = "test-pwd-\(UUID().uuidString)"

        addTeardownBlock {
            try? store.deleteCredential(accountId: oauthAccount)
            try? store.deleteCredential(accountId: passwordAccount)
        }

        let tokens = OAuthTokens(
            accessToken: "ya29.test-access-token",
            refreshToken: "1//test-refresh-token",
            expiresAt: Date(timeIntervalSince1970: 1_800_000_000),
            scope: "https://www.googleapis.com/auth/gmail.modify"
        )
        try store.saveOAuthTokens(tokens, accountId: oauthAccount)
        let loadedTokens = try store.loadOAuthTokens(accountId: oauthAccount)
        XCTAssertEqual(loadedTokens, tokens)

        // Update existing credential (upsert)
        let updatedTokens = OAuthTokens(accessToken: "ya29.rotated", refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt, scope: tokens.scope)
        try store.saveOAuthTokens(updatedTokens, accountId: oauthAccount)
        XCTAssertEqual(try store.loadOAuthTokens(accountId: oauthAccount), updatedTokens)

        // Delete OAuth credential
        try store.deleteCredential(accountId: oauthAccount)
        XCTAssertNil(try store.loadOAuthTokens(accountId: oauthAccount))

        // Password / App-Password roundtrip (QQ / 163 / iCloud)
        try store.savePassword("qq-auth-code-xyz", accountId: passwordAccount)
        XCTAssertEqual(try store.loadPassword(accountId: passwordAccount), "qq-auth-code-xyz")

        try store.deleteCredential(accountId: passwordAccount)
        XCTAssertNil(try store.loadPassword(accountId: passwordAccount))
    }

    func testInlineCIDAttachmentReplacement() {
        let sanitizer = HTMLSanitizer()
        let html = #"<p>Logo: <img src="cid:logo-header@aethermail" alt="logo"/></p>"#
        let resolved = sanitizer.resolveInlineCIDs(
            in: html,
            attachments: [
                InlineAttachmentPayload(
                    contentId: "<logo-header@aethermail>",
                    contentType: "image/png",
                    dataBase64: "iVBORw0KGgo="
                )
            ]
        )
        XCTAssertTrue(resolved.contains(#"src="data:image/png;base64,iVBORw0KGgo=""#))
        XCTAssertFalse(resolved.contains("cid:logo-header"))
    }

    @MainActor
    func testScrollForwardingWebViewFindsEnclosingScrollViewAndMeasuresTallHTML() async throws {
        // 1. Verify enclosingHostScrollView() discovers outer NSScrollView wrapper
        let hostScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 1000))
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()

        let webView = ScrollForwardingWKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 400), configuration: config)
        container.addSubview(webView)
        hostScroll.documentView = container
        XCTAssertTrue(webView.enclosingHostScrollView() === hostScroll)

        // 2. Verify tall email (> 6000px) renders with height beyond old 4800px cap when allowsContentJavaScript == false
        var paragraphs = ""
        for idx in 0..<260 {
            paragraphs += "<p style=\"height: 30px; margin: 4px 0;\">Paragraph line \(idx)</p>\n"
        }
        let html = SafeHTMLWebView.wrapDocument(paragraphs, isDark: true, blockRemoteImages: false)

        final class LoadSpy: NSObject, WKNavigationDelegate {
            var onFinish: (() -> Void)?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                onFinish?()
            }
        }

        let spy = LoadSpy()
        webView.navigationDelegate = spy
        let loadExp = expectation(description: "WKWebView finishes loading tall HTML")
        spy.onFinish = {
            loadExp.fulfill()
        }
        webView.loadHTMLString(html, baseURL: nil)
        await fulfillment(of: [loadExp], timeout: 10.0)

        var measuredHeight: CGFloat = 0
        let coord = SafeHTMLWebView.Coordinator(
            sanitizer: HTMLSanitizer(),
            contentHeight: Binding(get: { measuredHeight }, set: { measuredHeight = $0 })
        )
        coord.measureContentHeight(in: webView)
        try await Task.sleep(nanoseconds: 250_000_000)

        XCTAssertGreaterThan(measuredHeight, 6000, "Long HTML email must expand beyond 6000px instead of clipping at 4800px")
    }
}
