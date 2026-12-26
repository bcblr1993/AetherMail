import AppKit
import Foundation

public enum MailURLAction: Equatable, Sendable {
    case compose(to: String, cc: String, bcc: String, subject: String, body: String)
    case search(query: String)
    case openMessage(messageId: String)
    case syncAll
}

/// Parses RFC 6068 `mailto:` URLs and `aethermail://` automation deep links (Raycast / Alfred / Shortcuts).
public enum MailURLRouter {
    public static func parse(_ url: URL) -> MailURLAction? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "mailto":
            return parseMailto(url)
        case "aethermail":
            return parseAetherDeepLink(url)
        default:
            return nil
        }
    }

    private static func parseMailto(_ url: URL) -> MailURLAction {
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var toList: [String] = []
        if let rawPath = components?.path.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            toList.append(contentsOf: rawPath.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        }
        var ccList: [String] = []
        var bccList: [String] = []
        var subject = ""
        var body = ""

        for item in components?.queryItems ?? [] {
            let key = item.name.lowercased()
            let val = item.value ?? ""
            switch key {
            case "to":
                if !val.isEmpty { toList.append(val) }
            case "cc":
                if !val.isEmpty { ccList.append(val) }
            case "bcc":
                if !val.isEmpty { bccList.append(val) }
            case "subject":
                subject = val
            case "body":
                body = val
            default:
                break
            }
        }
        return .compose(
            to: toList.filter { !$0.isEmpty }.joined(separator: ", "),
            cc: ccList.filter { !$0.isEmpty }.joined(separator: ", "),
            bcc: bccList.filter { !$0.isEmpty }.joined(separator: ", "),
            subject: subject,
            body: body
        )
    }

    private static func parseAetherDeepLink(_ url: URL) -> MailURLAction? {
        let host = (url.host ?? "").lowercased()
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let queryMap = Dictionary(
            (components?.queryItems ?? []).map { ($0.name.lowercased(), $0.value ?? "") },
            uniquingKeysWith: { _, latest in latest }
        )

        switch host {
        case "compose", "new":
            return .compose(
                to: queryMap["to"] ?? "",
                cc: queryMap["cc"] ?? "",
                bcc: queryMap["bcc"] ?? "",
                subject: queryMap["subject"] ?? "",
                body: queryMap["body"] ?? ""
            )
        case "search":
            let q = queryMap["q"] ?? queryMap["query"] ?? ""
            return .search(query: q)
        case "message", "open":
            let pathId = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let messageId = !pathId.isEmpty ? pathId : (queryMap["id"] ?? "")
            guard !messageId.isEmpty else { return nil }
            return .openMessage(messageId: messageId)
        case "sync":
            return .syncAll
        default:
            return nil
        }
    }
}

@MainActor
public enum DefaultMailAppService {
    public static func isDefaultMailClient() -> Bool {
        guard let testURL = URL(string: "mailto:test@example.com"),
              let handlerURL = NSWorkspace.shared.urlForApplication(toOpen: testURL) else {
            return false
        }
        return handlerURL.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
    }

    public static func setAsDefaultMailClient() async -> String? {
        do {
            try await NSWorkspace.shared.setDefaultApplication(at: Bundle.main.bundleURL, toOpenURLsWithScheme: "mailto")
            return nil
        } catch {
            return "设为默认邮件客户端失败：\(error.localizedDescription)"
        }
    }
}
