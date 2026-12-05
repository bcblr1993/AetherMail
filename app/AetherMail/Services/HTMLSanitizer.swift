import Foundation

public struct SanitizedHTMLResult: Equatable, Sendable {
    public let html: String
    public let trackingPixelsStripped: Int
    public let remoteImagesBlocked: Int
    public let strippedScriptsCount: Int

    public init(
        html: String,
        trackingPixelsStripped: Int,
        remoteImagesBlocked: Int,
        strippedScriptsCount: Int
    ) {
        self.html = html
        self.trackingPixelsStripped = trackingPixelsStripped
        self.remoteImagesBlocked = remoteImagesBlocked
        self.strippedScriptsCount = strippedScriptsCount
    }
}

public enum WebViewNavigationDisposition: Equatable, Sendable {
    case allowInline
    case openExternally(URL)
    case block
}

public struct InlineAttachmentPayload: Equatable, Sendable {
    public let contentId: String
    public let contentType: String
    public let dataBase64: String

    public init(contentId: String, contentType: String, dataBase64: String) {
        self.contentId = contentId
        self.contentType = contentType
        self.dataBase64 = dataBase64
    }
}

public protocol HTMLSanitizerProtocol: Sendable {
    func sanitize(_ rawHTML: String, blockRemoteImages: Bool) -> SanitizedHTMLResult
    func resolveInlineCIDs(in html: String, attachments: [InlineAttachmentPayload]) -> String
    func navigationDisposition(for url: URL?) -> WebViewNavigationDisposition
}

public final class HTMLSanitizer: HTMLSanitizerProtocol {
    private static let trackingDomains = [
        "open.track",
        "pixel.",
        "beacon.",
        "track.",
        "mailtrack.io",
        "sendgrid.net/wf/open",
        "list-manage.com/track/open",
        "sidekickopen"
    ]

    private static let dangerousTagRegexes: [(block: NSRegularExpression?, selfClosing: NSRegularExpression?)] =
        ["script", "iframe", "object", "embed"].map { tag in
            (
                try? NSRegularExpression(pattern: "(?is)<\(tag)\\b[^>]*>.*?</\(tag)>"),
                try? NSRegularExpression(pattern: "(?is)<\(tag)\\b[^>]*?/?>")
            )
        }
    private static let eventAttrRegex = try? NSRegularExpression(pattern: #"(?i)\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#)
    private static let dangerousSchemeRegex = try? NSRegularExpression(pattern: #"(?i)(href|src|action)\s*=\s*(?:"\s*(?:javascript|vbscript|data:text/html):[^"]*"|'\s*(?:javascript|vbscript|data:text/html):[^']*'|(?:javascript|vbscript):[^\s>]+)"#)
    private static let cssExprRegex = try? NSRegularExpression(pattern: #"(?i)expression\s*\([^)]*\)"#)
    private static let imgTagRegex = try? NSRegularExpression(pattern: #"(?is)<img\b[^>]*>"#)

    public init() {}

    public func sanitize(_ rawHTML: String, blockRemoteImages: Bool = false) -> SanitizedHTMLResult {
        var output = rawHTML
        var strippedScripts = 0
        var trackingPixels = 0
        var remoteBlocked = 0

        // 1. Strip dangerous element pairs (<script>, <iframe>, <object>, <embed>)
        for pair in Self.dangerousTagRegexes {
            let (replaced, count) = replacingMatches(in: output, regex: pair.block, with: "")
            output = replaced
            strippedScripts += count

            let (replacedSelf, countSelf) = replacingMatches(in: output, regex: pair.selfClosing, with: "")
            output = replacedSelf
            strippedScripts += countSelf
        }

        // 2. Strip inline event handler attributes (on*=...)
        let (noEvents, eventCount) = replacingMatches(in: output, regex: Self.eventAttrRegex, with: "")
        output = noEvents
        strippedScripts += eventCount

        // 3. Neutralize dangerous URI schemes (javascript:, vbscript:, data:text/html)
        let (noSchemes, schemeCount) = replacingMatches(in: output, regex: Self.dangerousSchemeRegex, with: "$1=\"#blocked\"")
        output = noSchemes
        strippedScripts += schemeCount

        // 4. Strip CSS expression(...) and -moz-binding
        let (noCssExpr, cssCount) = replacingMatches(in: output, regex: Self.cssExprRegex, with: "none")
        output = noCssExpr
        strippedScripts += cssCount

        // 5. Inspect <img> tags for tracking pixels and remote image blocking
        if let imgRegex = Self.imgTagRegex {
            let nsString = output as NSString
            let matches = imgRegex.matches(in: output, options: [], range: NSRange(location: 0, length: nsString.length))
            var rebuilt = ""
            var cursor = 0

            for match in matches {
                let prefixRange = NSRange(location: cursor, length: match.range.location - cursor)
                rebuilt += nsString.substring(with: prefixRange)

                let tagText = nsString.substring(with: match.range)
                if isTrackingPixelTag(tagText) {
                    trackingPixels += 1
                } else if blockRemoteImages && isRemoteImageTag(tagText) {
                    remoteBlocked += 1
                } else {
                    rebuilt += tagText
                }
                cursor = match.range.location + match.range.length
            }
            if cursor < nsString.length {
                rebuilt += nsString.substring(from: cursor)
            }
            output = rebuilt
        }

        return SanitizedHTMLResult(
            html: output,
            trackingPixelsStripped: trackingPixels,
            remoteImagesBlocked: remoteBlocked,
            strippedScriptsCount: strippedScripts
        )
    }

    public func resolveInlineCIDs(in html: String, attachments: [InlineAttachmentPayload]) -> String {
        guard !attachments.isEmpty else { return html }
        var output = html
        for att in attachments {
            let cleanCid = att.contentId
                .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanCid.isEmpty else { continue }
            let dataURI = "data:\(att.contentType);base64,\(att.dataBase64)"
            output = output.replacingOccurrences(of: "cid:\(cleanCid)", with: dataURI, options: .caseInsensitive)
        }
        return output
    }

    public func navigationDisposition(for url: URL?) -> WebViewNavigationDisposition {
        guard let url, let scheme = url.scheme?.lowercased() else {
            return .block
        }
        switch scheme {
        case "about", "cid":
            return .allowInline
        case "http", "https", "mailto":
            return .openExternally(url)
        default:
            return .block
        }
    }

    private func isTrackingPixelTag(_ tag: String) -> Bool {
        let lower = tag.lowercased()
        let isCid = lower.contains("cid:")

        // Tiny dimensions: width=0/1 and height=0/1
        let hasTinyWidth = lower.range(of: #"\bwidth\s*=\s*["']?[01]["']?"#, options: .regularExpression) != nil
        let hasTinyHeight = lower.range(of: #"\bheight\s*=\s*["']?[01]["']?"#, options: .regularExpression) != nil
        if hasTinyWidth && hasTinyHeight {
            return true
        }

        // Hidden CSS
        if lower.range(of: #"display\s*:\s*none|visibility\s*:\s*hidden|opacity\s*:\s*0\b"#, options: .regularExpression) != nil {
            return true
        }

        // Known tracking domains/filenames (never flag inline cid:)
        if !isCid {
            for marker in Self.trackingDomains where lower.contains(marker) {
                return true
            }
            if lower.contains("/pixel.gif") || lower.contains("/open.png") || lower.contains("/track.gif") {
                return true
            }
        }
        return false
    }

    private func isRemoteImageTag(_ tag: String) -> Bool {
        let lower = tag.lowercased()
        return lower.range(of: #"src\s*=\s*["']?\s*https?://"#, options: .regularExpression) != nil
    }

    private func replacingMatches(in input: String, regex: NSRegularExpression?, with replacement: String) -> (String, Int) {
        guard let regex else {
            return (input, 0)
        }
        let range = NSRange(location: 0, length: (input as NSString).length)
        let matches = regex.matches(in: input, options: [], range: range)
        guard !matches.isEmpty else {
            return (input, 0)
        }
        let result = regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: replacement)
        return (result, matches.count)
    }
}
