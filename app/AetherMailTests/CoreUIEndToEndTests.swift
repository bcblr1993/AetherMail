import AppKit
import Network
import SwiftUI
import WebKit
import XCTest
@testable import AetherMail

// MARK: - Loopback Mail Server (Gmail REST + MS Graph)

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

private struct LoopbackGmailRecord: Sendable {
    let id: String
    let threadId: String
    let labelIds: [String]
    let snippet: String
    let internalDateMs: String
    let rawRFC822: Data
}

private struct LoopbackGraphRecord: Sendable {
    let id: String
    let conversationId: String
    let subject: String
    let fromName: String?
    let fromAddress: String
    let toAddress: String
    let receivedDateTime: String
    let bodyPreview: String
    let bodyContent: String
    let bodyContentType: String
    let isRead: Bool
    let isFlagged: Bool
    let hasAttachments: Bool
}

private final class LoopbackMailServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.aethermail.test.loopbackmail")
    let port: UInt16

    private let lock = NSLock()
    private var gmailProfileEmail = "alex@gmail.com"
    private var gmailMessages: [LoopbackGmailRecord] = []
    private var graphMessages: [LoopbackGraphRecord] = []
    private var failSendStatus: (status: String, body: String)?
    private(set) var sentPayloads: [String] = []
    private(set) var modifyCalls: [String] = []

    var baseURL: String { "http://127.0.0.1:\(port)" }

    init() async throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params, on: .any)
        self.listener = listener
        let q = self.queue
        listener.newConnectionHandler = { _ in }
        let boundPort = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<UInt16, Error>) in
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

    func stop() {
        listener.cancel()
    }

    func setGmailDataset(email: String = "alex@gmail.com", messages: [LoopbackGmailRecord]) {
        lock.lock()
        self.gmailProfileEmail = email
        self.gmailMessages = messages
        lock.unlock()
    }

    func setGraphDataset(_ messages: [LoopbackGraphRecord]) {
        lock.lock()
        self.graphMessages = messages
        lock.unlock()
    }

    func setFailSend(status: String, body: String) {
        lock.lock()
        self.failSendStatus = (status, body)
        lock.unlock()
    }

    func clearFailSend() {
        lock.lock()
        self.failSendStatus = nil
        lock.unlock()
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHTTPRequest(conn: conn, buffer: Data())
    }

    private func receiveHTTPRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] chunk, _, isComplete, _ in
            guard let self else {
                conn.cancel()
                return
            }
            var accumulated = buffer
            if let chunk {
                accumulated.append(chunk)
            }
            let separator = Data("\r\n\r\n".utf8)
            if let headerRange = accumulated.range(of: separator) {
                let headerData = accumulated[..<headerRange.lowerBound]
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let contentLength = Self.parseContentLength(from: headerText)
                let bodyStart = headerRange.upperBound
                if accumulated.count - bodyStart >= contentLength || isComplete {
                    let bodyEnd = min(accumulated.count, bodyStart + contentLength)
                    let bodyData = accumulated[bodyStart..<bodyEnd]
                    let bodyStr = String(data: bodyData, encoding: .utf8) ?? ""
                    let firstLine = headerText.split(separator: "\r\n", maxSplits: 1).first.map(String.init) ?? ""
                    let parts = firstLine.split(separator: " ")
                    let method = parts.first.map(String.init) ?? "GET"
                    let target = parts.dropFirst().first.map(String.init) ?? "/"

                    let (status, jsonBody) = self.routeRequest(method: method, target: target, body: bodyStr)
                    let payloadBytes = Data(jsonBody.utf8)
                    let respHeaders = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(payloadBytes.count)\r\nConnection: close\r\n\r\n"
                    var responseData = Data(respHeaders.utf8)
                    responseData.append(payloadBytes)
                    conn.send(content: responseData, completion: .contentProcessed { _ in
                        conn.cancel()
                    })
                    return
                }
            }
            if isComplete {
                conn.cancel()
                return
            }
            self.receiveHTTPRequest(conn: conn, buffer: accumulated)
        }
    }

    private static func parseContentLength(from headerText: String) -> Int {
        for line in headerText.split(separator: "\r\n") {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if name == "content-length" {
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    return Int(val) ?? 0
                }
            }
        }
        return 0
    }

    private func routeRequest(method: String, target: String, body: String) -> (String, String) {
        let path = target.split(separator: "?", maxSplits: 1).first.map(String.init) ?? target
        lock.lock()
        let email = gmailProfileEmail
        let gMsgs = gmailMessages
        let oMsgs = graphMessages
        let sendErr = failSendStatus
        lock.unlock()

        switch (method, path) {
        case ("GET", "/gmail/v1/users/me/profile"):
            return ("200 OK", encodeJSON(["emailAddress": email, "historyId": "1000"]))

        case ("GET", "/gmail/v1/users/me/labels"):
            return ("200 OK", encodeJSON([
                "labels": [
                    ["id": "INBOX", "name": "INBOX"],
                    ["id": "SENT", "name": "SENT"],
                    ["id": "TRASH", "name": "TRASH"],
                    ["id": "STARRED", "name": "STARRED"],
                    ["id": "ARCHIVE", "name": "ARCHIVE"]
                ]
            ]))

        case ("GET", "/gmail/v1/users/me/messages"):
            let queryStr = target.split(separator: "?", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
            var maxResults = gMsgs.count
            var offset = 0
            for pair in queryStr.split(separator: "&") {
                let kv = pair.split(separator: "=", maxSplits: 1)
                if kv.count == 2 {
                    if kv[0] == "maxResults", let n = Int(kv[1]), n > 0 {
                        maxResults = n
                    } else if kv[0] == "pageToken", let off = Int(kv[1]), off >= 0 {
                        offset = off
                    }
                }
            }
            let safeStart = min(offset, gMsgs.count)
            let safeEnd = min(safeStart + maxResults, gMsgs.count)
            let slice = Array(gMsgs[safeStart..<safeEnd])
            let refs = slice.map { ["id": $0.id, "threadId": $0.threadId] }
            var resp: [String: Any] = ["messages": refs]
            if safeEnd < gMsgs.count {
                resp["nextPageToken"] = "\(safeEnd)"
            }
            return ("200 OK", encodeJSON(resp))

        case ("POST", "/gmail/v1/users/me/messages/batchModify"):
            lock.lock()
            modifyCalls.append(body)
            lock.unlock()
            return ("200 OK", "{}")

        case ("POST", "/gmail/v1/users/me/messages/send"):
            if let sendErr {
                return (sendErr.status, sendErr.body)
            }
            lock.lock()
            sentPayloads.append(body)
            let seq = sentPayloads.count
            lock.unlock()
            return ("200 OK", encodeJSON(["id": "sent-\(seq)"]))

        case ("GET", "/v1.0/me/mailFolders"):
            return ("200 OK", encodeJSON([
                "value": [
                    ["id": "inbox", "displayName": "Inbox", "unreadItemCount": 1, "totalItemCount": oMsgs.count],
                    ["id": "sentitems", "displayName": "Sent Items", "unreadItemCount": 0, "totalItemCount": 0],
                    ["id": "archive", "displayName": "Archive", "unreadItemCount": 0, "totalItemCount": 0],
                    ["id": "deleteditems", "displayName": "Deleted Items", "unreadItemCount": 0, "totalItemCount": 0]
                ]
            ]))

        case ("GET", "/v1.0/me/mailFolders/inbox/messages"),
             ("GET", "/v1.0/me/mailFolders/inbox/messages/delta"):
            let values: [[String: Any]] = oMsgs.map { msg in
                var fromObj: [String: Any] = ["address": msg.fromAddress]
                if let name = msg.fromName {
                    fromObj["name"] = name
                }
                return [
                    "id": msg.id,
                    "conversationId": msg.conversationId,
                    "subject": msg.subject,
                    "bodyPreview": msg.bodyPreview,
                    "receivedDateTime": msg.receivedDateTime,
                    "isRead": msg.isRead,
                    "hasAttachments": msg.hasAttachments,
                    "flag": ["flagStatus": msg.isFlagged ? "flagged" : "notFlagged"],
                    "from": ["emailAddress": fromObj],
                    "toRecipients": [["emailAddress": ["address": msg.toAddress]]],
                    "body": ["contentType": msg.bodyContentType, "content": msg.bodyContent]
                ]
            }
            return ("200 OK", encodeJSON(["value": values, "@odata.deltaLink": "\(baseURL)/v1.0/me/mailFolders/inbox/messages/delta?token=1"]))

        default:
            let prefix = "/gmail/v1/users/me/messages/"
            if method == "GET", path.hasPrefix(prefix) {
                let msgId = String(path.dropFirst(prefix.count))
                if let rec = gMsgs.first(where: { $0.id == msgId }) {
                    let rawB64URL = Self.base64URLEncode(rec.rawRFC822)
                    return ("200 OK", encodeJSON([
                        "id": rec.id,
                        "threadId": rec.threadId,
                        "labelIds": rec.labelIds,
                        "snippet": rec.snippet,
                        "internalDate": rec.internalDateMs,
                        "raw": rawB64URL
                    ]))
                }
            }
            return ("404 Not Found", #"{"error":"not_found"}"#)
        }
    }

    private func encodeJSON(_ obj: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

// MARK: - RFC822 MIME Builder

private enum MIMEBuilder {
    static func rfc2047(_ text: String) -> String {
        if text.allSatisfy({ $0.isASCII }) {
            return text
        }
        return "=?UTF-8?B?\(Data(text.utf8).base64EncodedString())?="
    }

    static func simpleHTMLMessage(
        fromName: String?,
        fromAddress: String,
        to: [String],
        cc: [String] = [],
        subject: String,
        messageId: String,
        dateRFC2822: String = "Sat, 06 Dec 2026 09:00:00 +0800",
        textBody: String,
        htmlBody: String
    ) -> Data {
        let fromHeader = fromName.map { "\"\(rfc2047($0))\" <\(fromAddress)>" } ?? fromAddress
        var headers = [
            "From: \(fromHeader)",
            "To: \(to.joined(separator: ", "))"
        ]
        if !cc.isEmpty {
            headers.append("Cc: \(cc.joined(separator: ", "))")
        }
        headers.append("Subject: \(rfc2047(subject))")
        headers.append("Date: \(dateRFC2822)")
        headers.append("Message-ID: \(messageId)")
        headers.append("MIME-Version: 1.0")
        let boundary = "AetherAltBoundary_\(UUID().uuidString.prefix(8))"
        headers.append("Content-Type: multipart/alternative; boundary=\"\(boundary)\"")

        let textB64 = Data(textBody.utf8).base64EncodedString()
        let htmlB64 = Data(htmlBody.utf8).base64EncodedString()

        let body = """
        --\(boundary)\r
        Content-Type: text/plain; charset="utf-8"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(textB64)\r
        --\(boundary)\r
        Content-Type: text/html; charset="utf-8"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(htmlB64)\r
        --\(boundary)--\r
        """
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    static func messageWithAttachment(
        fromName: String?,
        fromAddress: String,
        to: [String],
        cc: [String] = [],
        subject: String,
        messageId: String,
        dateRFC2822: String = "Sat, 06 Dec 2026 08:00:00 +0800",
        textBody: String,
        htmlBody: String,
        attachmentFilename: String,
        attachmentContentType: String,
        attachmentData: Data
    ) -> Data {
        let fromHeader = fromName.map { "\"\(rfc2047($0))\" <\(fromAddress)>" } ?? fromAddress
        var headers = [
            "From: \(fromHeader)",
            "To: \(to.joined(separator: ", "))"
        ]
        if !cc.isEmpty {
            headers.append("Cc: \(cc.joined(separator: ", "))")
        }
        headers.append("Subject: \(rfc2047(subject))")
        headers.append("Date: \(dateRFC2822)")
        headers.append("Message-ID: \(messageId)")
        headers.append("MIME-Version: 1.0")
        let mixedBoundary = "AetherMixed_\(UUID().uuidString.prefix(8))"
        let altBoundary = "AetherAlt_\(UUID().uuidString.prefix(8))"
        headers.append("Content-Type: multipart/mixed; boundary=\"\(mixedBoundary)\"")

        let textB64 = Data(textBody.utf8).base64EncodedString()
        let htmlB64 = Data(htmlBody.utf8).base64EncodedString()
        let attB64 = attachmentData.base64EncodedString()
        let encodedName = rfc2047(attachmentFilename)

        let body = """
        --\(mixedBoundary)\r
        Content-Type: multipart/alternative; boundary="\(altBoundary)"\r
        \r
        --\(altBoundary)\r
        Content-Type: text/plain; charset="utf-8"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(textB64)\r
        --\(altBoundary)\r
        Content-Type: text/html; charset="utf-8"\r
        Content-Transfer-Encoding: base64\r
        \r
        \(htmlB64)\r
        --\(altBoundary)--\r
        --\(mixedBoundary)\r
        Content-Type: \(attachmentContentType); name="\(encodedName)"\r
        Content-Transfer-Encoding: base64\r
        Content-Disposition: attachment; filename="\(encodedName)"\r
        \r
        \(attB64)\r
        --\(mixedBoundary)--\r
        """
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    static func mislabeledUSASCIIWithGBKBody(
        fromName: String,
        fromAddress: String,
        to: [String],
        subject: String,
        messageId: String,
        gbkText: String
    ) -> Data {
        let cfEnc = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
        let bodyBytes = gbkText.data(using: String.Encoding(rawValue: nsEnc)) ?? Data(gbkText.utf8)
        let headers = [
            "From: \"\(rfc2047(fromName))\" <\(fromAddress)>",
            "To: \(to.joined(separator: ", "))",
            "Subject: \(rfc2047(subject))",
            "Date: Sat, 06 Dec 2026 07:30:00 +0800",
            "Message-ID: \(messageId)",
            "MIME-Version: 1.0",
            "Content-Type: text/plain; charset=\"us-ascii\"",
            "Content-Transfer-Encoding: 8bit"
        ]
        var data = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        data.append(bodyBytes)
        return data
    }
}

// MARK: - CoreUIEndToEndTests

@MainActor
final class CoreUIEndToEndTests: XCTestCase {
    private func makeTempDir(prefix: String = "aethermail-e2e") throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeTestKeychain() -> KeychainStore {
        let service = "com.aethermail.tests.e2e.\(UUID().uuidString)"
        return KeychainStore(service: service)
    }

    private func pumpMainRunLoop(seconds: TimeInterval = 0.03) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: seconds))
    }

    private func waitUntil(
        timeout: TimeInterval = 8.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while Date() < deadline {
            pumpMainRunLoop(seconds: 0.03)
            if condition() {
                return true
            }
            try? await Task.sleep(nanoseconds: 40_000_000)
        }
        pumpMainRunLoop(seconds: 0.03)
        return condition()
    }

    private func findViews<T: NSView>(ofType type: T.Type, in root: NSView) -> [T] {
        var matches: [T] = []
        if let typed = root as? T {
            matches.append(typed)
        }
        for sub in root.subviews {
            matches.append(contentsOf: findViews(ofType: type, in: sub))
        }
        return matches
    }

    private func makeVerticalScrollWheelEvent(deltaY: Int32) -> NSEvent? {
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: deltaY,
            wheel2: 0,
            wheel3: 0
        ) else {
            return nil
        }
        return NSEvent(cgEvent: cg)
    }

    private func buildUltraLongFullDocumentNewsletterHTML() -> String {
        var bodyParts: [String] = []
        bodyParts.append("<header style=\"padding: 24px; background: #1e293b; color: #f8fafc;\"><h1>AetherMail Quarterly Engineering Digest</h1><p>Full HTML Newsletter Layout Stress Test</p></header>")
        for idx in 1...270 {
            bodyParts.append("<p style=\"margin: 12px 0; line-height: 1.7;\">Paragraph \(idx): Deep dive into local-first SQLite WAL durability, Tantivy bilingual segmentation, and WKWebView scroll forwarding across tall newsletters.</p>")
            if idx % 45 == 0 {
                bodyParts.append("<section style=\"min-height: 360px; padding: 20px; border: 1px solid #cbd5e1; margin: 16px 0;\"><h2>Section \(idx / 45)</h2><p>Extended benchmark summary block with tall vertical footprint.</p></section>")
            }
        }
        bodyParts.append("""
        <div style="overflow-x: auto;">
          <table style="width: 1400px; border-collapse: collapse;">
            <tr>
              <th style="width: 350px; border: 1px solid #94a3b8; padding: 8px;">Metric</th>
              <th style="width: 350px; border: 1px solid #94a3b8; padding: 8px;">SQLite WAL</th>
              <th style="width: 350px; border: 1px solid #94a3b8; padding: 8px;">Tantivy + jieba</th>
              <th style="width: 350px; border: 1px solid #94a3b8; padding: 8px;">Apple Silicon</th>
            </tr>
            <tr>
              <td style="border: 1px solid #94a3b8; padding: 8px;">100k Search p95</td>
              <td style="border: 1px solid #94a3b8; padding: 8px;">4.2 ms</td>
              <td style="border: 1px solid #94a3b8; padding: 8px;">18.5 ms</td>
              <td style="border: 1px solid #94a3b8; padding: 8px;">M-series arm64</td>
            </tr>
          </table>
        </div>
        """)
        bodyParts.append("<footer style=\"padding: 24px;\"><p>End of ultra-long newsletter document.</p></footer>")

        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8" />
          <style>
            html, body { height: 100%; overflow: hidden; margin: 0; }
          </style>
        </head>
        <body>
          <div style="height: 100%; overflow: auto;">
            \(bodyParts.joined(separator: "\n"))
          </div>
        </body>
        </html>
        """
    }

    private func seedMultiAccountDataset(
        client: AetherCoreClient,
        server: LoopbackMailServer,
        now: Date = Date()
    ) async throws -> (gmail: AccountConfig, outlook: AccountConfig) {
        let gmailAccount = AccountConfig(
            id: "acc-gmail-e2e",
            email: "alex@gmail.com",
            displayName: "工作 Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce,
            apiBaseUrl: server.baseURL
        )
        let outlookAccount = AccountConfig(
            id: "acc-outlook-e2e",
            email: "alex.chen@outlook.com",
            displayName: "Outlook 邮箱",
            provider: .outlook,
            authKind: .oauth2Pkce,
            apiBaseUrl: server.baseURL
        )
        _ = try await client.upsertAccount(gmailAccount)
        _ = try await client.upsertAccount(outlookAccount)

        let t0 = Int64(now.timeIntervalSince1970 * 1000)
        let otpRaw = MIMEBuilder.simpleHTMLMessage(
            fromName: "GitHub",
            fromAddress: "noreply@github.com",
            to: ["alex@gmail.com"],
            subject: "[GitHub] 登录验证码：849201",
            messageId: "<otp-e2e-1@github.com>",
            textBody: "您的登录验证码是 849201，10 分钟内有效。请勿泄露给他人。",
            htmlBody: "<p>您的登录验证码是 <strong>849201</strong>，10 分钟内有效。</p>"
        )
        let billRaw = MIMEBuilder.messageWithAttachment(
            fromName: "招商银行信用卡",
            fromAddress: "ccsvc@message.cmbchina.com",
            to: ["alex@gmail.com"],
            cc: ["finance@acme.io"],
            subject: "招商银行信用卡电子账单",
            messageId: "<bill-e2e-2@cmbchina.com>",
            textBody: "尊敬的客户，本期账单应还金额 ¥4,280.50，最后还款日：2026-12-22。详情请查阅附件电子账单。",
            htmlBody: "<div><p>尊敬的客户，本期账单应还 <b>¥4,280.50</b>，最后还款日：2026-12-22。</p><img src=\"https://open.track.example/pixel.gif\" width=\"1\" height=\"1\" /></div>",
            attachmentFilename: "电子账单_202611.pdf",
            attachmentContentType: "application/pdf",
            attachmentData: Data("%PDF-1.4 mock statement bytes".utf8)
        )
        let logisticsRaw = MIMEBuilder.simpleHTMLMessage(
            fromName: "顺丰速运",
            fromAddress: "notify@sf-express.com",
            to: ["alex@gmail.com"],
            subject: "顺丰速运快件派送通知",
            messageId: "<sf-e2e-3@sf-express.com>",
            textBody: "您的顺丰快件运单号 SF1429883102918 正在派送中，预计 2026-12-06 送达。",
            htmlBody: "<p>您的顺丰快件运单号 <code>SF1429883102918</code> 正在派送中。</p>"
        )

        server.setGmailDataset(email: gmailAccount.email, messages: [
            LoopbackGmailRecord(
                id: "gm-otp",
                threadId: "th-otp",
                labelIds: ["INBOX", "UNREAD"],
                snippet: "您的登录验证码是 849201",
                internalDateMs: "\(t0 - 60_000)",
                rawRFC822: otpRaw
            ),
            LoopbackGmailRecord(
                id: "gm-bill",
                threadId: "th-bill",
                labelIds: ["INBOX", "UNREAD", "STARRED"],
                snippet: "本期账单应还 ¥4,280.50",
                internalDateMs: "\(t0 - 120_000)",
                rawRFC822: billRaw
            ),
            LoopbackGmailRecord(
                id: "gm-logistics",
                threadId: "th-logistics",
                labelIds: ["INBOX"],
                snippet: "运单号 SF1429883102918 正在派送中",
                internalDateMs: "\(t0 - 180_000)",
                rawRFC822: logisticsRaw
            )
        ])

        let isoFormatter = ISO8601DateFormatter()
        server.setGraphDataset([
            LoopbackGraphRecord(
                id: "ol-roadmap",
                conversationId: "conv-roadmap",
                subject: "Q4 Engineering Roadmap Review",
                fromName: "Alice Engineering",
                fromAddress: "alice.eng@contoso.com",
                toAddress: outlookAccount.email,
                receivedDateTime: isoFormatter.string(from: now.addingTimeInterval(-30)),
                bodyPreview: "Please review the Q4 engineering roadmap milestones before Friday.",
                bodyContent: "<p>Hi team, please review the Q4 engineering roadmap milestones and performance targets before Friday.</p>",
                bodyContentType: "html",
                isRead: false,
                isFlagged: false,
                hasAttachments: false
            )
        ])

        let creds = CredentialPayload.oauth2(
            accessToken: "e2e-test-access-token",
            refreshToken: "e2e-test-refresh-token",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "mail.readwrite"
        )
        try await client.syncAccount(accountId: gmailAccount.id, credentials: creds, fullSync: true)
        try await client.syncAccount(accountId: outlookAccount.id, credentials: creds, fullSync: true)
        return (gmailAccount, outlookAccount)
    }

    // MARK: - 1. Long HTML Reading & Live Scroll E2E (Real NSWindow + NSHostingView + WKWebView + NSScrollView)

    func testLongHTMLReadingAndLiveScrollInRealNSWindow() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-scroll")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let keychain = makeTestKeychain()

        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let gmailAccount = AccountConfig(
            id: "acc-scroll-gmail",
            email: "reader@gmail.com",
            displayName: "Scroll Test Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce,
            apiBaseUrl: server.baseURL
        )
        _ = try await client.upsertAccount(gmailAccount)

        let ultraLongHTML = buildUltraLongFullDocumentNewsletterHTML()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let longRaw = MIMEBuilder.simpleHTMLMessage(
            fromName: "Engineering Newsletter",
            fromAddress: "digest@newsletter.dev",
            to: [gmailAccount.email],
            subject: "Ultra-Long Full-Document HTML Newsletter",
            messageId: "<long-newsletter-1@newsletter.dev>",
            textBody: "Plain text fallback for long newsletter",
            htmlBody: ultraLongHTML
        )
        let shortRaw = MIMEBuilder.simpleHTMLMessage(
            fromName: "Short Sender",
            fromAddress: "short@newsletter.dev",
            to: [gmailAccount.email],
            subject: "Second Short Message for Scroll Reset",
            messageId: "<short-msg-2@newsletter.dev>",
            textBody: "Short body",
            htmlBody: "<html><body><p>Short second email body.</p></body></html>"
        )

        server.setGmailDataset(email: gmailAccount.email, messages: [
            LoopbackGmailRecord(
                id: "msg-long",
                threadId: "th-long",
                labelIds: ["INBOX", "UNREAD"],
                snippet: "Ultra-long newsletter",
                internalDateMs: "\(nowMs)",
                rawRFC822: longRaw
            ),
            LoopbackGmailRecord(
                id: "msg-short",
                threadId: "th-short",
                labelIds: ["INBOX"],
                snippet: "Short second email",
                internalDateMs: "\(nowMs - 60_000)",
                rawRFC822: shortRaw
            )
        ])

        let creds = CredentialPayload.oauth2(
            accessToken: "scroll-token",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            scope: nil
        )
        try await client.syncAccount(accountId: gmailAccount.id, credentials: creds, fullSync: true)

        let inboxVM = InboxViewModel(coreClient: client)
        await inboxVM.loadInitial()
        XCTAssertEqual(inboxVM.messages.count, 2)

        let longId = "\(gmailAccount.id)::msg-long"
        let shortId = "\(gmailAccount.id)::msg-short"
        await inboxVM.selectMessage(id: longId)
        XCTAssertEqual(inboxVM.selectedMessageDetail?.summary.id, longId)

        let rootView = ReadingPaneView(
            inboxVM: inboxVM,
            coreClient: client,
            keychainStore: keychain,
            sanitizer: HTMLSanitizer(),
            onReply: { _ in },
            onReplyAll: { _ in },
            onForward: { _ in },
            onOpenAddAccount: {},
            onLoadDemoData: {}
        )
        .frame(width: 1280, height: 820)

        let hostingView = NSHostingView(rootView: rootView)
        hostingView.frame = NSRect(x: 0, y: 0, width: 1280, height: 820)

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1280, height: 820),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hostingView
        window.layoutIfNeeded()
        window.makeKeyAndOrderFront(nil)
        defer {
            window.contentView = nil
            window.close()
        }

        // (a) & (b): Wait for ScrollForwardingWKWebView and measured height > 5000 (not stuck at 320 or clipped at 4800)
        var foundWebView: ScrollForwardingWKWebView?
        var foundScrollView: NSScrollView?
        let ready = await waitUntil(timeout: 10.0) {
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            let webViews = self.findViews(ofType: ScrollForwardingWKWebView.self, in: hostingView)
            guard let wv = webViews.first,
                  let sv = wv.enclosingHostScrollView(),
                  let docView = sv.documentView else {
                return false
            }
            foundWebView = wv
            foundScrollView = sv
            return wv.frame.height > 5000 && docView.frame.height > sv.contentView.bounds.height + 2000
        }

        let webView = try XCTUnwrap(foundWebView, "ScrollForwardingWKWebView must exist in NSHostingView hierarchy")
        let hostScrollView = try XCTUnwrap(foundScrollView, "Enclosing scrollable NSScrollView must exist")
        let docView = try XCTUnwrap(hostScrollView.documentView, "NSScrollView must have a documentView")

        XCTAssertTrue(
            ready,
            "Expected full-HTML newsletter to expand > 5000pt and make enclosing NSScrollView scrollable; got webView.frame.height=\(webView.frame.height), docView.frame.height=\(docView.frame.height), contentView.height=\(hostScrollView.contentView.bounds.height)"
        )
        XCTAssertGreaterThan(webView.frame.height, 5000, "WKWebView height must exceed 5000pt (not stuck at initial height or clipped at 4800px)")
        XCTAssertGreaterThan(docView.frame.height, hostScrollView.contentView.bounds.height + 2000)

        // (c): Dispatch vertical scrollWheel events to ScrollForwardingWKWebView and verify outer NSScrollView scrolls near bottom
        let initialY = docView.visibleRect.origin.y
        XCTAssertLessThanOrEqual(initialY, 10, "Initial scroll position should start at top")

        for _ in 0..<60 {
            if let ev = makeVerticalScrollWheelEvent(deltaY: -250) {
                webView.scrollWheel(with: ev)
            }
            pumpMainRunLoop(seconds: 0.01)
        }
        let scrolled = await waitUntil(timeout: 2.0) {
            docView.visibleRect.origin.y > initialY + 1000
        }
        XCTAssertTrue(scrolled, "Outer NSScrollView did not scroll vertically after scrollWheel events (origin.y=\(docView.visibleRect.origin.y))")

        let maxScrollY = max(0, docView.frame.height - hostScrollView.contentView.bounds.height)
        let afterScrollY = docView.visibleRect.origin.y
        XCTAssertGreaterThan(afterScrollY, initialY + 1000, "visibleRect.origin.y must increase significantly")
        XCTAssertGreaterThan(afterScrollY, maxScrollY * 0.70, "visibleRect.origin.y (\(afterScrollY)) should reach near bottom (maxScrollY=\(maxScrollY))")

        // (d): Switch to second message and verify scroll position resets to top (visibleRect.origin.y <= 10)
        await inboxVM.selectMessage(id: shortId)
        XCTAssertEqual(inboxVM.selectedMessageDetail?.summary.id, shortId)

        let resetOk = await waitUntil(timeout: 5.0) {
            window.layoutIfNeeded()
            hostingView.layoutSubtreeIfNeeded()
            guard let sv = webView.enclosingHostScrollView(),
                  let dv = sv.documentView else {
                return false
            }
            return dv.visibleRect.origin.y <= 2
        }
        let finalScrollY = (webView.enclosingHostScrollView()?.documentView?.visibleRect.origin.y) ?? 999
        XCTAssertTrue(resetOk, "Switching to second message must reset scroll position to top (visibleRect.origin.y <= 2, got \(finalScrollY))")
    }

    // MARK: - 2. Real Rust FFI Multi-Account Inbox, Filters, Extractors & Mutations E2E

    func testRealFFIMultiAccountInboxFiltersExtractorsAndMutations() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-inbox")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let (gmailAcc, outlookAcc) = try await seedMultiAccountDataset(client: client, server: server)

        let inboxVM = InboxViewModel(coreClient: client)
        await inboxVM.loadInitial()
        XCTAssertNil(inboxVM.errorMessage)
        XCTAssertEqual(inboxVM.accounts.count, 2)
        XCTAssertEqual(inboxVM.unifiedCount, 4)
        XCTAssertEqual(inboxVM.unreadTotalCount, 3) // gm-otp, gm-bill, ol-roadmap
        XCTAssertEqual(inboxVM.otpCount, 1)
        XCTAssertEqual(inboxVM.inTransitLogisticsCount, 1)
        XCTAssertEqual(inboxVM.starredCount, 1)
        XCTAssertEqual(inboxVM.totalBillsFormatted, "¥4,280.50")

        // Verify real Rust Smart Extractors
        let otpId = "\(gmailAcc.id)::gm-otp"
        let billId = "\(gmailAcc.id)::gm-bill"
        let logisticsId = "\(gmailAcc.id)::gm-logistics"
        let outlookMsgId = "\(outlookAcc.id)::ol-roadmap"

        if case let .otp(otp)? = inboxVM.extractionsByMessageId[otpId]?.data {
            XCTAssertEqual(otp.code, "849201")
        } else {
            XCTFail("Expected real Rust OTP extraction for \(otpId)")
        }
        if case let .bill(bill)? = inboxVM.extractionsByMessageId[billId]?.data {
            XCTAssertEqual(bill.amount, "4280.50")
            XCTAssertEqual(bill.currency, "CNY")
            XCTAssertEqual(bill.dueDate, "2026-12-22")
        } else {
            XCTFail("Expected real Rust Bill extraction for \(billId)")
        }
        if case let .logistics(log)? = inboxVM.extractionsByMessageId[logisticsId]?.data {
            XCTAssertEqual(log.trackingNumber, "SF1429883102918")
            XCTAssertEqual(log.carrier, "顺丰速运")
        } else {
            XCTFail("Expected real Rust Logistics extraction for \(logisticsId)")
        }

        // Verify tracking pixel stripped by real Rust MIME sanitizer
        let billDetail = try await client.getMessage(messageId: billId)
        XCTAssertGreaterThanOrEqual(billDetail.summary.trackingPixelsStripped, 1)
        XCTAssertEqual(billDetail.attachments.first?.filename, "电子账单_202611.pdf")

        // Quick filter pills: All / Unread / Smart / Attachments
        inboxVM.setQuickFilter(.all)
        XCTAssertEqual(inboxVM.filteredMessages.count, 4)

        inboxVM.setQuickFilter(.unread)
        XCTAssertEqual(Set(inboxVM.filteredMessages.map(\.id)), Set([otpId, billId, outlookMsgId]))

        inboxVM.setQuickFilter(.extracted)
        XCTAssertEqual(Set(inboxVM.filteredMessages.map(\.id)), Set([otpId, billId, logisticsId]))

        inboxVM.setQuickFilter(.attachment)
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [billId])
        inboxVM.setQuickFilter(.all)

        // Smart views & account views
        await inboxVM.selectView(.otp)
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [otpId])
        await inboxVM.selectView(.bill)
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [billId])
        await inboxVM.selectView(.logistics)
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [logisticsId])
        await inboxVM.selectView(.account(outlookAcc.id))
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [outlookMsgId])
        await inboxVM.selectView(.unified)

        // Mutations: Mark Read -> Mark Unread -> Star -> Unstar -> Archive -> Trash -> Permanent Delete
        await inboxVM.selectMessage(id: otpId)
        let afterRead = try await client.getMessage(messageId: otpId)
        XCTAssertTrue(afterRead.summary.isRead)
        XCTAssertEqual(inboxVM.unreadTotalCount, 2)

        await inboxVM.toggleReadSelected() // back to unread
        let afterUnread = try await client.getMessage(messageId: otpId)
        XCTAssertFalse(afterUnread.summary.isRead)
        XCTAssertEqual(inboxVM.unreadTotalCount, 3)

        await inboxVM.toggleStarSelected() // star otpId
        let afterStar = try await client.getMessage(messageId: otpId)
        XCTAssertTrue(afterStar.summary.isStarred)
        XCTAssertEqual(inboxVM.starredCount, 2)

        await inboxVM.toggleStarSelected() // unstar otpId
        let afterUnstar = try await client.getMessage(messageId: otpId)
        XCTAssertFalse(afterUnstar.summary.isStarred)
        XCTAssertEqual(inboxVM.starredCount, 1)

        // Archive otpId
        await inboxVM.archiveSelected()
        XCTAssertEqual(inboxVM.unifiedCount, 3)
        XCTAssertEqual(inboxVM.archiveCount, 1)
        let archivedDetail = try await client.getMessage(messageId: otpId)
        let gmailFolders = try await client.listFolders(accountId: gmailAcc.id)
        let archiveFolder = try XCTUnwrap(gmailFolders.first(where: { $0.role == .archive }))
        XCTAssertEqual(archivedDetail.summary.folderId, archiveFolder.id)

        // Move logisticsId to Trash, then switch to Trash and permanently delete
        await inboxVM.selectMessage(id: logisticsId)
        await inboxVM.moveSelectedToTrash()
        XCTAssertEqual(inboxVM.unifiedCount, 2)
        XCTAssertEqual(inboxVM.trashCount, 1)

        await inboxVM.selectView(.trash)
        XCTAssertEqual(inboxVM.filteredMessages.map(\.id), [logisticsId])
        await inboxVM.selectMessage(id: logisticsId)
        await inboxVM.moveSelectedToTrash() // permanent delete when already in trash
        XCTAssertEqual(inboxVM.trashCount, 0)

        do {
            _ = try await client.getMessage(messageId: logisticsId)
            XCTFail("Permanently deleted message must no longer exist in SQLite")
        } catch let CoreClientError.rpcError(err) {
            XCTAssertEqual(err.code, .notFound)
        }
    }

    // MARK: - 3. Real Tantivy Search E2E

    func testRealTantivyBilingualAndOperatorSearch() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-search")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let (gmailAcc, outlookAcc) = try await seedMultiAccountDataset(client: client, server: server)

        // Also ingest a mislabeled charset="us-ascii" email carrying GBK Chinese bytes
        let gbkRaw = MIMEBuilder.mislabeledUSASCIIWithGBKBody(
            fromName: "腾讯云计费中心",
            fromAddress: "billing@cloud.tencent.com",
            to: [gmailAcc.email],
            subject: "腾讯云电子发票通知",
            messageId: "<gbk-e2e-4@cloud.tencent.com>",
            gbkText: "尊敬的用户，您的腾讯云发票已开具，金额 ¥128.00。"
        )
        let gbkMs = Int64(Date().timeIntervalSince1970 * 1000) - 240_000
        server.setGmailDataset(email: gmailAcc.email, messages: [
            LoopbackGmailRecord(
                id: "gm-gbk",
                threadId: "th-gbk",
                labelIds: ["INBOX", "UNREAD"],
                snippet: "腾讯云电子发票通知",
                internalDateMs: "\(gbkMs)",
                rawRFC822: gbkRaw
            )
        ])
        let creds = CredentialPayload.oauth2(
            accessToken: "e2e-test-access-token",
            refreshToken: "e2e-test-refresh-token",
            expiresAt: Date().addingTimeInterval(3600),
            scope: "mail.readwrite"
        )
        try await client.syncAccount(accountId: gmailAcc.id, credentials: creds, fullSync: true)

        let billId = "\(gmailAcc.id)::gm-bill"
        let otpId = "\(gmailAcc.id)::gm-otp"
        let gbkId = "\(gmailAcc.id)::gm-gbk"
        let roadmapId = "\(outlookAcc.id)::ol-roadmap"

        // Verify mislabeled charset=us-ascii GBK body decoded cleanly without replacement chars
        let gbkDetail = try await client.getMessage(messageId: gbkId)
        XCTAssertTrue(gbkDetail.textBody?.contains("腾讯云发票") == true, "Expected GBK body decoded cleanly, got \(gbkDetail.textBody ?? "nil")")
        XCTAssertFalse(gbkDetail.textBody?.contains("\u{FFFD}") == true, "Decoded body must not contain mojibake replacement chars")

        let inboxVM = InboxViewModel(coreClient: client)
        await inboxVM.loadInitial()
        await inboxVM.selectMessage(id: otpId)

        let searchVM = SearchViewModel(coreClient: client, debounceNanoseconds: 10_000_000)
        searchVM.open()

        // Chinese keyword (including GBK-decoded message)
        searchVM.query = "招商银行"
        await searchVM.executeSearchNow()
        XCTAssertEqual(searchVM.results.map(\.message.id), [billId])

        searchVM.query = "腾讯云"
        await searchVM.executeSearchNow()
        XCTAssertTrue(searchVM.results.contains(where: { $0.message.id == gbkId }))

        // English keyword
        searchVM.query = "roadmap"
        await searchVM.executeSearchNow()
        XCTAssertEqual(searchVM.results.map(\.message.id), [roadmapId])

        // from: operator with subdomain email (ccsvc@message.cmbchina.com)
        searchVM.query = "from:cmbchina.com"
        await searchVM.executeSearchNow()
        XCTAssertEqual(searchVM.results.map(\.message.id), [billId])

        // has:attachment operator
        let parsedHasAtt = try await client.parseSearchQuery("has:attachment")
        let billBeforeSearch = try await client.getMessage(messageId: billId)
        searchVM.query = "has:attachment"
        await searchVM.executeSearchNow()
        XCTAssertEqual(
            searchVM.results.map(\.message.id),
            [billId],
            "has:attachment failed! bill.hasAttachments=\(billBeforeSearch.summary.hasAttachments), parsed=\(parsedHasAtt), totalHits=\(searchVM.totalHits), err=\(searchVM.errorMessage ?? "nil")"
        )

        // is:unread operator
        let parsedIsUnread = try await client.parseSearchQuery("is:unread")
        searchVM.query = "is:unread"
        await searchVM.executeSearchNow()
        XCTAssertTrue(
            searchVM.results.contains(where: { $0.message.id == billId }),
            "Expected is:unread search to match unread messages (billId=\(billId)); parsed=\(parsedIsUnread), hits=\(searchVM.results.map(\.message.id)), err=\(searchVM.errorMessage ?? "nil")"
        )
        XCTAssertFalse(
            searchVM.results.contains(where: { $0.message.id == otpId }),
            "Read message otpId must NOT appear in is:unread results"
        )

        // folder: operator
        searchVM.query = "folder:inbox"
        await searchVM.executeSearchNow()
        XCTAssertTrue(searchVM.results.contains(where: { $0.message.id == billId }))

        // Selecting a search result opens exact message detail
        searchVM.query = "roadmap"
        await searchVM.executeSearchNow()
        let hit = try XCTUnwrap(searchVM.results.first(where: { $0.message.id == roadmapId }))
        await searchVM.selectResult(hit) { jumpedId in
            await inboxVM.selectMessage(id: jumpedId)
        }
        XCTAssertFalse(searchVM.isPresented)
        XCTAssertEqual(inboxVM.selectedMessageId, roadmapId)
        XCTAssertEqual(inboxVM.selectedMessageDetail?.summary.id, roadmapId)

        // Clearing query restores empty search results and preserves inbox list
        searchVM.open()
        searchVM.query = ""
        await searchVM.executeSearchNow()
        XCTAssertEqual(inboxVM.unifiedCount, 5)
        searchVM.close()
        XCTAssertFalse(searchVM.isPresented)
    }

    // MARK: - 4. Real Rules Engine E2E

    func testRealRulesEngineCreateToggleBackfillAndDelete() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-rules")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let (gmailAcc, _) = try await seedMultiAccountDataset(client: client, server: server)
        let logisticsId = "\(gmailAcc.id)::gm-logistics"

        let rulesVM = RulesViewModel(coreClient: client)
        await rulesVM.loadRules()
        XCTAssertTrue(rulesVM.rules.isEmpty)

        await rulesVM.createRule(
            name: "顺丰物流自动星标",
            condition: RuleConditionGroup(
                op: .and,
                predicates: [
                    RulePredicate(field: .fromDomain, operatorKind: .equals, value: "sf-express.com")
                ]
            ),
            actions: [.star, .addLabel(label: "VIP物流"), .markRead]
        )
        XCTAssertEqual(rulesVM.rules.count, 1)
        let ruleId = try XCTUnwrap(rulesVM.rules.first?.id)
        let listedAfterCreate = try await client.listRules()
        XCTAssertEqual(listedAfterCreate.count, 1)

        // Toggle disabled -> verify SQLite -> toggle enabled -> verify SQLite
        await rulesVM.toggleRule(id: ruleId)
        XCTAssertEqual(rulesVM.rules.first?.enabled, false)
        let listedAfterDisable = try await client.listRules()
        XCTAssertEqual(listedAfterDisable.first?.enabled, false)

        await rulesVM.toggleRule(id: ruleId)
        XCTAssertEqual(rulesVM.rules.first?.enabled, true)
        let listedAfterEnable = try await client.listRules()
        XCTAssertEqual(listedAfterEnable.first?.enabled, true)

        // Dry run backfill
        await rulesVM.triggerBackfill(ruleId: ruleId, accountId: gmailAcc.id, dryRun: true)
        XCTAssertEqual(rulesVM.lastBackfillResult?.matchedCount, 1)
        XCTAssertEqual(rulesVM.lastBackfillResult?.modifiedCount, 0)
        let afterDryRun = try await client.getMessage(messageId: logisticsId)
        XCTAssertFalse(afterDryRun.summary.isStarred)

        // Real retroactive backfill -> verify real SQLite state mutation
        await rulesVM.triggerBackfill(ruleId: ruleId, accountId: gmailAcc.id, dryRun: false)
        XCTAssertEqual(rulesVM.lastBackfillResult?.matchedCount, 1)
        XCTAssertEqual(rulesVM.lastBackfillResult?.modifiedCount, 1)

        let mutated = try await client.getMessage(messageId: logisticsId)
        XCTAssertTrue(mutated.summary.isStarred)
        XCTAssertTrue(mutated.summary.isRead)
        XCTAssertTrue(mutated.summary.labels.contains("VIP物流"))

        // Delete rule -> verify removed in SQLite
        await rulesVM.deleteRule(id: ruleId)
        XCTAssertTrue(rulesVM.rules.isEmpty)
        let listedAfterDelete = try await client.listRules()
        XCTAssertTrue(listedAfterDelete.isEmpty)
    }

    // MARK: - 5. Compose & Quick Reply E2E

    func testComposePrefillValidationAttachmentsAndSendErrorSurfacing() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-compose")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let (gmailAcc, outlookAcc) = try await seedMultiAccountDataset(client: client, server: server)
        let billId = "\(gmailAcc.id)::gm-bill"
        let billDetail = try await client.getMessage(messageId: billId)

        let draftURL = dir.appendingPathComponent("compose-draft.json")
        let draftStorage = FileDraftStorage(fileURL: draftURL)
        let composeVM = ComposeViewModel(
            coreClient: client,
            draftStorage: draftStorage,
            undoDelaySeconds: 1,
            tickNanoseconds: 10_000_000
        )

        // New compose + empty validation
        composeVM.open(accounts: [gmailAcc, outlookAcc])
        XCTAssertEqual(composeVM.validationError(), "请输入有效的收件人邮箱地址")

        composeVM.updateDraft(to: "invalid-address")
        XCTAssertEqual(composeVM.validationError(), "请输入有效的收件人邮箱地址")

        composeVM.updateDraft(to: "partner@example.com", subject: "Draft Check", body: "Hello draft")
        XCTAssertNil(composeVM.validationError())
        await composeVM.saveDraftNow()
        let loadedDraft = await draftStorage.loadDraft()
        XCTAssertEqual(loadedDraft?.subject, "Draft Check")

        // Reply prefill
        composeVM.openReply(to: billDetail, accounts: [gmailAcc, outlookAcc])
        XCTAssertEqual(composeVM.selectedAccountId, gmailAcc.id)
        XCTAssertEqual(composeVM.toText, "ccsvc@message.cmbchina.com")
        XCTAssertEqual(composeVM.subject, "Re: 招商银行信用卡电子账单")
        XCTAssertEqual(composeVM.inReplyTo, "<bill-e2e-2@cmbchina.com>")
        XCTAssertTrue(composeVM.bodyText.contains("ccsvc@message.cmbchina.com"))

        // Reply All prefill (includes Cc, excludes own address)
        composeVM.openReplyAll(to: billDetail, accounts: [gmailAcc, outlookAcc])
        XCTAssertEqual(composeVM.toText, "ccsvc@message.cmbchina.com")
        XCTAssertEqual(composeVM.ccText, "finance@acme.io")

        // Forward prefill + attachment add/remove
        composeVM.openForward(original: billDetail, accounts: [gmailAcc, outlookAcc])
        XCTAssertEqual(composeVM.toText, "")
        XCTAssertEqual(composeVM.subject, "Fwd: 招商银行信用卡电子账单")
        XCTAssertTrue(composeVM.bodyText.contains("Forwarded Message"))

        composeVM.addAttachment(filename: "report.txt", contentType: "text/plain", data: Data("report".utf8))
        composeVM.addAttachment(filename: "extra.txt", contentType: "text/plain", data: Data("extra".utf8))
        XCTAssertEqual(composeVM.attachments.count, 2)
        composeVM.removeAttachment(at: 1)
        XCTAssertEqual(composeVM.attachments.map(\.filename), ["report.txt"])

        // Friendly send error surfacing via real CoreClient -> loopback 500
        composeVM.updateDraft(to: "recipient@example.com")
        server.setFailSend(status: "500 Internal Server Error", body: #"{"error":{"message":"SMTP gateway unavailable"}}"#)
        composeVM.queueSend { _ in
            .oauth2(accessToken: "token-ok", refreshToken: nil, expiresAt: nil, scope: nil)
        }
        let sawFailure = await waitUntil(timeout: 5.0) {
            !composeVM.isPendingUndoSend && composeVM.errorMessage != nil
        }
        XCTAssertTrue(sawFailure)
        XCTAssertFalse(composeVM.didDispatchSend)
        XCTAssertFalse(composeVM.errorMessage?.isEmpty ?? true)

        // Successful send clears draft and delivers raw RFC822 to server
        server.clearFailSend()
        composeVM.queueSend { _ in
            .oauth2(accessToken: "token-ok", refreshToken: nil, expiresAt: nil, scope: nil)
        }
        let sawSuccess = await waitUntil(timeout: 5.0) {
            composeVM.didDispatchSend
        }
        XCTAssertTrue(sawSuccess)
        XCTAssertNil(composeVM.errorMessage)
        XCTAssertEqual(server.sentPayloads.count, 1)
        let clearedDraft = await draftStorage.loadDraft()
        XCTAssertNil(clearedDraft)
    }

    // MARK: - 6. Accounts & Settings E2E

    func testAccountsLifecycleAvatarFallbackAndSettingsPersistence() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-accounts")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let keychain = makeTestKeychain()
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let (gmailAcc, outlookAcc) = try await seedMultiAccountDataset(client: client, server: server)
        try keychain.saveOAuthTokens(OAuthTokens(accessToken: "acc1-tok"), accountId: gmailAcc.id)
        try keychain.saveOAuthTokens(OAuthTokens(accessToken: "acc2-tok"), accountId: outlookAcc.id)
        addTeardownBlock {
            try? keychain.deleteCredential(accountId: gmailAcc.id)
            try? keychain.deleteCredential(accountId: outlookAcc.id)
        }

        let inboxVM = InboxViewModel(coreClient: client)
        await inboxVM.loadInitial()
        XCTAssertEqual(inboxVM.accounts.count, 2)

        // Rename account -> verify persisted in SQLite
        await inboxVM.renameAccount(id: gmailAcc.id, newName: "主力工作 Gmail")
        let updatedAccounts = try await client.listAccounts()
        XCTAssertEqual(updatedAccounts.first(where: { $0.id == gmailAcc.id })?.displayName, "主力工作 Gmail")

        // Avatar fallback: numeric QQ URL vs 404 fallback leaves cachedImage nil (monogram fallback)
        let suiteName = "com.aethermail.tests.settings.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let avatarCacheDir = dir.appendingPathComponent("avatar-cache", isDirectory: true)
        let config = URLSessionConfiguration.ephemeral
        let avatarSession = URLSession(configuration: config)
        let avatarService = AccountAvatarService(session: avatarSession, defaults: defaults, cacheDirectory: avatarCacheDir)

        let qqNumAcc = AccountConfig(id: "acc-qq-num", email: "1029384@qq.com", provider: .qq, authKind: .appPassword)
        XCTAssertEqual(
            AccountAvatarService.avatarURL(for: qqNumAcc)?.absoluteString,
            "https://q1.qlogo.cn/g?b=qq&nk=1029384&s=100"
        )
        avatarService.saveCustomAvatarURL("\(server.baseURL)/missing-avatar.png", forAccountId: gmailAcc.id)
        await avatarService.loadAvatarIfNeeded(for: gmailAcc)
        XCTAssertNil(avatarService.cachedImage(for: gmailAcc), "404 avatar should fall back cleanly to monogram without caching broken image")

        // Delete account -> verify SQLite messages, Tantivy index, and Keychain cleaned up
        await inboxVM.deleteAccount(id: gmailAcc.id, keychainStore: keychain)
        let remainingAccounts = try await client.listAccounts()
        XCTAssertEqual(remainingAccounts.map(\.id), [outlookAcc.id])
        XCTAssertNil(try keychain.loadOAuthTokens(accountId: gmailAcc.id))

        let postDeleteSearch = try await client.searchMessages(SearchRequest(query: "招商银行"))
        XCTAssertEqual(postDeleteSearch.totalHits, 0, "Deleted account messages must be removed from Tantivy index")

        let stats = try await client.getStorageStats()
        XCTAssertEqual(stats.accountCount, 1)
        XCTAssertEqual(stats.messageCount, 1)

        // Settings persistence (OAuthClientIdStore & AppUpdaterService backed by isolated UserDefaults)
        let oauthStore = OAuthClientIdStore(defaults: defaults)
        oauthStore.saveClientId("google-client-e2e", for: .gmail)
        oauthStore.saveClientId("ms-client-e2e", for: .outlook)
        let reloadedOAuthStore = OAuthClientIdStore(defaults: defaults)
        XCTAssertEqual(reloadedOAuthStore.clientId(for: .gmail), "google-client-e2e")
        XCTAssertEqual(reloadedOAuthStore.clientId(for: .outlook), "ms-client-e2e")

        let updater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            feedURL: "\(server.baseURL)/appcast.json",
            requireCodeSign: false,
            userDefaults: defaults
        )
        updater.feedURLString = "https://updates.example.com/custom-appcast.json"
        updater.autoCheckOnLaunch = false
        let reloadedUpdater = AppUpdaterService(
            currentVersion: "1.4.1",
            currentBuild: 7,
            requireCodeSign: false,
            userDefaults: defaults
        )
        XCTAssertEqual(reloadedUpdater.feedURLString, "https://updates.example.com/custom-appcast.json")
        XCTAssertFalse(reloadedUpdater.autoCheckOnLaunch)
    }

    // MARK: - 7. >200 Messages Pagination & Folder Count Accuracy E2E

    func testOver200MessagesPaginationAndFolderCountAccuracy() async throws {
        let dir = try makeTempDir(prefix: "aethermail-e2e-200plus")
        let client = try AetherCoreClient(config: CoreConfig(dataDir: dir.path, logLevel: "warn", enableSearch: true))
        let server = try await LoopbackMailServer()
        defer { server.stop() }

        let gmailAcc = AccountConfig(
            id: "acc-bulk-gmail",
            email: "bulk@gmail.com",
            displayName: "Bulk Gmail",
            provider: .gmail,
            authKind: .oauth2Pkce,
            apiBaseUrl: server.baseURL
        )
        _ = try await client.upsertAccount(gmailAcc)

        let baseMs = Int64(Date().timeIntervalSince1970 * 1000)
        var records: [LoopbackGmailRecord] = []
        records.reserveCapacity(210)
        for i in 1...210 {
            let isUnread = (i % 2 == 1)
            let labels = isUnread ? ["INBOX", "UNREAD"] : ["INBOX"]
            let raw = MIMEBuilder.simpleHTMLMessage(
                fromName: "Bulk Sender \(i)",
                fromAddress: "sender\(i)@bulk.example",
                to: [gmailAcc.email],
                subject: "Bulk Mail #\(i)",
                messageId: "<bulk-\(i)@bulk.example>",
                textBody: "Bulk message body number \(i)",
                htmlBody: "<p>Bulk message body number \(i)</p>"
            )
            records.append(LoopbackGmailRecord(
                id: String(format: "gm-%03d", i),
                threadId: "th-\(i)",
                labelIds: labels,
                snippet: "Bulk message \(i)",
                internalDateMs: "\(baseMs - Int64(i) * 10_000)",
                rawRFC822: raw
            ))
        }
        server.setGmailDataset(email: gmailAcc.email, messages: records)

        let creds = CredentialPayload.oauth2(
            accessToken: "bulk-token",
            refreshToken: nil,
            expiresAt: Date().addingTimeInterval(3600),
            scope: nil
        )
        // Initial sync (25) + paginated backfill (up to 200 per page) ingests all 210 messages
        try await client.syncAccount(accountId: gmailAcc.id, credentials: creds, fullSync: true)
        var pageToken: String? = "25"
        while let pt = pageToken {
            let res = try await client.backfillHistory(
                accountId: gmailAcc.id,
                credentials: creds,
                beforeUid: nil,
                pageToken: pt,
                batchLimit: 200,
                historyDays: nil
            )
            pageToken = res.hasMore ? res.nextPageToken : nil
        }

        // Archive 2 older messages (beyond top 200), trash 2 older messages, and send 2 new messages
        try await client.archiveMessages(messageIds: ["\(gmailAcc.id)::gm-209", "\(gmailAcc.id)::gm-210"], archiveFolderId: nil)
        try await client.mutateMessages(messageIds: ["\(gmailAcc.id)::gm-207", "\(gmailAcc.id)::gm-208"], mutation: .moveToFolder(folderId: "trash"))
        for s in 1...2 {
            try await client.sendMessage(
                ComposeMessage(accountId: gmailAcc.id, to: [EmailAddress(address: "dest\(s)@example.com")], subject: "Sent \(s)", textBody: "Sent body \(s)"),
                credentials: creds,
                localRef: "sent-ref-\(s)"
            )
        }

        let inboxVM = InboxViewModel(coreClient: client)
        await inboxVM.loadInitial()

        XCTAssertEqual(inboxVM.sentCount, 2, "Sent count must not be dropped when inbox has >200 messages")
        XCTAssertEqual(inboxVM.archiveCount, 2, "Archive count must not be dropped when inbox has >200 messages")
        XCTAssertEqual(inboxVM.trashCount, 2, "Trash count must not be dropped when inbox has >200 messages")
        XCTAssertEqual(inboxVM.unifiedCount, 206, "Unified inbox count must reflect all 206 remaining inbox messages")

        await inboxVM.selectView(.sent)
        XCTAssertEqual(inboxVM.filteredMessages.count, 2)
        await inboxVM.selectView(.archive)
        XCTAssertEqual(inboxVM.filteredMessages.count, 2)
        await inboxVM.selectView(.trash)
        XCTAssertEqual(inboxVM.filteredMessages.count, 2)
        await inboxVM.selectView(.unified)

        // Paginate any remaining items if nextCursor is present
        while inboxVM.nextCursor != nil {
            await inboxVM.loadMoreMessages()
        }
        XCTAssertEqual(inboxVM.filteredMessages.count, 206)
    }
}
