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
    private static let docMetadataTagRegexes: [NSRegularExpression?] = [
        try? NSRegularExpression(pattern: #"(?is)<!doctype\b[^>]*>"#),
        try? NSRegularExpression(pattern: #"(?is)</?(?:html|head|body)\b[^>]*>"#),
        try? NSRegularExpression(pattern: #"(?is)<title\b[^>]*>.*?</title>"#),
        try? NSRegularExpression(pattern: #"(?is)<(?:meta|base|link)\b[^>]*?/?>"#)
    ]
    private static let styleBlockRegex = try? NSRegularExpression(pattern: #"(?is)(<style\b[^>]*>)(.*?)(</style>)"#)
    private static let inlineStyleAttrRegex = try? NSRegularExpression(pattern: #"(?is)(\bstyle\s*=\s*)(["'])(.*?)\2"#)
    private static let cssImportRegex = try? NSRegularExpression(pattern: #"(?i)@import\b[^;]*;?"#)
    private static let cssMozBindingRegex = try? NSRegularExpression(pattern: #"(?i)-moz-binding\s*:[^;]*(?:;|$)"#)
    private static let cssHtmlBodySelectorRegex = try? NSRegularExpression(pattern: #"(?im)(^|[},\s])(?:html|body)\b(?=\s*[,{.\s:#\[])"#)
    private static let cssHeightTrapRegex = try? NSRegularExpression(pattern: #"(?i)\b(min-height|max-height|height)\s*:\s*(?:100%|100vh|100dvh)(?:\s*!important)?\s*(?=;|\}|$)"#)
    private static let cssOverflowTrapRegex = try? NSRegularExpression(pattern: #"(?i)\boverflow(?:-y)?\s*:\s*(?:hidden|auto|scroll)(?:\s*!important)?\s*(?=;|\}|$)"#)
    private static let cssPositionFixedRegex = try? NSRegularExpression(pattern: #"(?i)\bposition\s*:\s*(?:fixed|sticky)(?:\s*!important)?\s*(?=;|\}|$)"#)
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

        // 5. Unwrap full-document wrappers (<!DOCTYPE>, <html>, <head>, <body>, <meta>, <base>, <link>, <title>)
        // while keeping <style> blocks from <head> and sanitizing height/overflow/fixed CSS traps.
        for docRegex in Self.docMetadataTagRegexes {
            let (cleaned, _) = replacingMatches(in: output, regex: docRegex, with: "")
            output = cleaned
        }
        output = sanitizeStyleBlocks(in: output)
        output = sanitizeInlineStyles(in: output)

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
            let cleanType = att.contentType
                .split(separator: ";")
                .first
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? "application/octet-stream"
            let dataURI = "data:\(cleanType);base64,\(att.dataBase64)"
            let escaped = NSRegularExpression.escapedPattern(for: cleanCid)
            if let regex = try? NSRegularExpression(pattern: "(?i)cid:\(escaped)(?=[\"'\\s)>;]|$)") {
                let range = NSRange(location: 0, length: (output as NSString).length)
                let template = NSRegularExpression.escapedTemplate(for: dataURI)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: template)
            }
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
        if isCid {
            return false
        }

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

        // Known tracking domains/filenames
        for marker in Self.trackingDomains where lower.contains(marker) {
            return true
        }
        if lower.contains("/pixel.gif") || lower.contains("/open.png") || lower.contains("/track.gif") {
            return true
        }
        return false
    }

    private func sanitizeStyleBlocks(in html: String) -> String {
        guard let regex = Self.styleBlockRegex else { return html }
        let nsString = html as NSString
        let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return html }

        var rebuilt = ""
        var cursor = 0
        for match in matches {
            let prefixRange = NSRange(location: cursor, length: match.range.location - cursor)
            rebuilt += nsString.substring(with: prefixRange)

            let openTag = nsString.substring(with: match.range(at: 1))
            var css = nsString.substring(with: match.range(at: 2))
            let closeTag = nsString.substring(with: match.range(at: 3))

            css = replacingMatches(in: css, regex: Self.cssImportRegex, with: "").0
            css = replacingMatches(in: css, regex: Self.cssMozBindingRegex, with: "").0
            css = replacingMatches(in: css, regex: Self.cssHtmlBodySelectorRegex, with: "$1#__aether_root").0
            css = sanitizeCSSDeclarations(css)

            rebuilt += openTag + css + closeTag
            cursor = match.range.location + match.range.length
        }
        if cursor < nsString.length {
            rebuilt += nsString.substring(from: cursor)
        }
        return rebuilt
    }

    private func sanitizeInlineStyles(in html: String) -> String {
        guard let regex = Self.inlineStyleAttrRegex else { return html }
        let nsString = html as NSString
        let matches = regex.matches(in: html, options: [], range: NSRange(location: 0, length: nsString.length))
        guard !matches.isEmpty else { return html }

        var rebuilt = ""
        var cursor = 0
        for match in matches {
            let prefixRange = NSRange(location: cursor, length: match.range.location - cursor)
            rebuilt += nsString.substring(with: prefixRange)

            let attrPrefix = nsString.substring(with: match.range(at: 1))
            let quote = nsString.substring(with: match.range(at: 2))
            let styleBody = nsString.substring(with: match.range(at: 3))
            let sanitizedBody = sanitizeCSSDeclarations(styleBody)

            rebuilt += attrPrefix + quote + sanitizedBody + quote
            cursor = match.range.location + match.range.length
        }
        if cursor < nsString.length {
            rebuilt += nsString.substring(from: cursor)
        }
        return rebuilt
    }

    private func sanitizeCSSDeclarations(_ css: String) -> String {
        var result = css
        result = replacingMatches(in: result, regex: Self.cssMozBindingRegex, with: "").0
        if let heightRegex = Self.cssHeightTrapRegex {
            let ns = result as NSString
            let matches = heightRegex.matches(in: result, options: [], range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var out = ""
                var cur = 0
                for m in matches {
                    out += ns.substring(with: NSRange(location: cur, length: m.range.location - cur))
                    let prop = ns.substring(with: m.range(at: 1)).lowercased()
                    switch prop {
                    case "min-height": out += "min-height: 0"
                    case "max-height": out += "max-height: none"
                    default: out += "height: auto"
                    }
                    cur = m.range.location + m.range.length
                }
                if cur < ns.length { out += ns.substring(from: cur) }
                result = out
            }
        }
        result = replacingMatches(in: result, regex: Self.cssOverflowTrapRegex, with: "overflow-y: visible").0
        result = replacingMatches(in: result, regex: Self.cssPositionFixedRegex, with: "position: relative").0
        return result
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
