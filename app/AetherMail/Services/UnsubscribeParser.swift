import Foundation

public struct UnsubscribeInfo: Equatable, Sendable {
    public let httpsURL: URL?
    public let mailtoURL: URL?
    public let supportsOneClickPost: Bool

    public var primaryURL: URL? {
        httpsURL ?? mailtoURL
    }

    public init(httpsURL: URL? = nil, mailtoURL: URL? = nil, supportsOneClickPost: Bool = false) {
        self.httpsURL = httpsURL
        self.mailtoURL = mailtoURL
        self.supportsOneClickPost = supportsOneClickPost
    }
}

/// Parses RFC 2369 `List-Unsubscribe` and RFC 8058 `List-Unsubscribe-Post` headers safely.
public enum UnsubscribeParser {
    public static func parse(headers: [HeaderPair]) -> UnsubscribeInfo? {
        let unsubValues = headers
            .filter { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("List-Unsubscribe") == .orderedSame }
            .map(\.value)
        guard !unsubValues.isEmpty else { return nil }

        let combined = unsubValues.joined(separator: ", ")
        var httpsURL: URL?
        var httpFallbackURL: URL?
        var mailtoURL: URL?

        // Extract angle-bracketed tokens per RFC 2369: `<https://...>, <mailto:...>`
        var candidates: [String] = []
        var cursor = combined.startIndex
        while let open = combined[cursor...].firstIndex(of: "<"),
              let close = combined[open...].firstIndex(of: ">") {
            let inside = String(combined[combined.index(after: open)..<close])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !inside.isEmpty {
                candidates.append(inside)
            }
            cursor = combined.index(after: close)
        }
        if candidates.isEmpty {
            candidates = combined
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }

        for raw in candidates {
            guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { continue }
            switch scheme {
            case "https":
                if httpsURL == nil, let host = url.host, !host.isEmpty {
                    httpsURL = url
                }
            case "http":
                if httpFallbackURL == nil, let host = url.host, !host.isEmpty {
                    httpFallbackURL = url
                }
            case "mailto":
                if mailtoURL == nil {
                    mailtoURL = url
                }
            default:
                continue
            }
        }

        let resolvedWeb = httpsURL ?? httpFallbackURL
        guard resolvedWeb != nil || mailtoURL != nil else { return nil }

        let supportsOneClick = headers.contains { hdr in
            hdr.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare("List-Unsubscribe-Post") == .orderedSame
                && hdr.value.localizedCaseInsensitiveContains("One-Click")
        }

        return UnsubscribeInfo(
            httpsURL: resolvedWeb,
            mailtoURL: mailtoURL,
            supportsOneClickPost: supportsOneClick && httpsURL != nil
        )
    }
}
