import AppKit
import QuickLookUI
import SwiftUI
import WebKit

final class ScrollForwardingWKWebView: WKWebView {
    var onWidthChanged: (() -> Void)?
    var hasHorizontalOverflow: Bool = false
    private var lastMeasuredWidth: CGFloat = 0

    func enclosingHostScrollView() -> NSScrollView? {
        var current = superview
        while let view = current {
            if let sv = view as? NSScrollView {
                return sv
            }
            current = view.superview
        }
        return nil
    }

    override func scrollWheel(with event: NSEvent) {
        let dx = abs(event.scrollingDeltaX)
        let dy = abs(event.scrollingDeltaY)
        if hasHorizontalOverflow && dx > dy * 2.0 && dx > 1.0 {
            super.scrollWheel(with: event)
            return
        }
        if let hostScrollView = enclosingHostScrollView() {
            hostScrollView.scrollWheel(with: event)
        } else {
            nextResponder?.scrollWheel(with: event)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if newSize.width > 40 && abs(newSize.width - lastMeasuredWidth) > 2 {
            lastMeasuredWidth = newSize.width
            onWidthChanged?()
        }
    }
}

struct SafeHTMLWebView: NSViewRepresentable {
    let html: String
    let blockRemoteImages: Bool
    let sanitizer: HTMLSanitizer
    var inlineAttachments: [InlineAttachmentPayload] = []
    var zoomScale: CGFloat = 1.0
    var forceLightCanvas: Bool = false
    var findQuery: String = ""
    var findTriggerToken: Int = 0
    var findBackwards: Bool = false
    var onFindResult: ((Bool) -> Void)? = nil
    @Binding var contentHeight: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator(sanitizer: sanitizer, contentHeight: $contentHeight)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.websiteDataStore = .nonPersistent()

        let webView = ScrollForwardingWKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        let coord = context.coordinator
        webView.onWidthChanged = { [weak webView, weak coord] in
            guard let webView, let coord else { return }
            Task { @MainActor in
                coord.scheduleDebouncedMeasure(in: webView)
            }
        }
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        let isDark = (colorScheme == .dark) && !forceLightCanvas
        let coord = context.coordinator
        let needsReload = coord.lastRawHTML != html
            || coord.lastBlockRemoteImages != blockRemoteImages
            || coord.lastInlineAttachments != inlineAttachments
            || coord.lastIsDark != isDark
            || abs(coord.lastZoomScale - zoomScale) >= 0.005

        if needsReload {
            coord.lastRawHTML = html
            coord.lastBlockRemoteImages = blockRemoteImages
            coord.lastInlineAttachments = inlineAttachments
            coord.lastIsDark = isDark
            coord.lastZoomScale = zoomScale

            let sanitized = sanitizer.sanitize(html, blockRemoteImages: blockRemoteImages)
            let resolvedHTML = sanitizer.resolveInlineCIDs(in: sanitized.html, attachments: inlineAttachments)
            let wrapped = Self.wrapDocument(resolvedHTML, isDark: isDark, blockRemoteImages: blockRemoteImages, zoomScale: zoomScale)
            if coord.lastLoadedHTML != wrapped {
                coord.lastLoadedHTML = wrapped
                if let forwarding = webView as? ScrollForwardingWKWebView {
                    forwarding.hasHorizontalOverflow = false
                }
                webView.loadHTMLString(wrapped, baseURL: nil)
            }
        }

        if coord.lastFindQuery != findQuery || coord.lastFindTriggerToken != findTriggerToken {
            coord.lastFindQuery = findQuery
            coord.lastFindTriggerToken = findTriggerToken
            let trimmed = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                webView.evaluateJavaScript("window.getSelection()?.removeAllRanges()", completionHandler: nil)
                onFindResult?(true)
            } else {
                let config = WKFindConfiguration()
                config.caseSensitive = false
                config.wraps = true
                config.backwards = findBackwards
                let report = onFindResult
                webView.find(trimmed, configuration: config) { result in
                    Task { @MainActor in
                        report?(result.matchFound)
                    }
                }
            }
        }
    }

    static func wrapDocument(_ bodyHTML: String, isDark: Bool, blockRemoteImages: Bool, zoomScale: CGFloat = 1.0) -> String {
        let textColor = isDark ? "#E5E7EB" : "#111827"
        let mutedColor = isDark ? "#9CA3AF" : "#6B7280"
        let borderColor = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.1)"
        let linkColor = isDark ? "#60A5FA" : "#2563EB"
        let imgPolicy = blockRemoteImages ? "cid: data:" : "cid: https: http: data:"
        let fontPx = String(format: "%.1f", 13.5 * Double(zoomScale))
        return """
        <!doctype html>
        <html>
        <head>
          <meta charset="utf-8" />
          <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src \(imgPolicy); style-src 'unsafe-inline';" />
          <style>
            :root { color-scheme: \(isDark ? "dark" : "light"); }
            html, body {
              margin: 0;
              padding: 0;
              height: auto;
              min-height: 0;
              max-height: none;
              overflow-y: hidden;
              overflow-x: auto;
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
              font-size: \(fontPx)px;
              line-height: 1.65;
              color: \(textColor);
              background: transparent;
              word-break: break-word;
            }
            #__aether_root {
              padding: 4px 2px 16px 2px;
              box-sizing: border-box;
              width: 100%;
              height: auto;
              overflow: visible;
            }
            a { color: \(linkColor); }
            blockquote {
              margin: 10px 0;
              padding-left: 12px;
              border-left: 3px solid \(borderColor);
              color: \(mutedColor);
            }
            pre, code {
              font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
              font-size: 12px;
            }
            table { border-collapse: collapse; }
            img { max-width: 100%; height: auto; border-radius: 6px; }
          </style>
        </head>
        <body><div id="__aether_root">\(bodyHTML)</div>
        <style>
          html, body {
            height: auto !important;
            min-height: 0 !important;
            max-height: none !important;
            overflow-y: hidden !important;
            overflow-x: auto !important;
            position: static !important;
          }
          #__aether_root {
            height: auto !important;
            min-height: 0 !important;
            max-height: none !important;
            overflow-y: visible !important;
            position: static !important;
          }
        </style>
        </body>
        </html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let sanitizer: HTMLSanitizer
        @Binding var contentHeight: CGFloat
        var lastLoadedHTML: String = ""
        var lastRawHTML: String?
        var lastBlockRemoteImages: Bool?
        var lastInlineAttachments: [InlineAttachmentPayload]?
        var lastIsDark: Bool = false
        var lastZoomScale: CGFloat = 1.0
        var lastFindQuery: String = ""
        var lastFindTriggerToken: Int = 0
        private var pendingMeasureTask: Task<Void, Never>?
        private var resizeMeasureTask: Task<Void, Never>?

        init(sanitizer: HTMLSanitizer, contentHeight: Binding<CGFloat>) {
            self.sanitizer = sanitizer
            self._contentHeight = contentHeight
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if case let .openExternally(url) = sanitizer.navigationDisposition(for: navigationAction.request.url) {
                NSWorkspace.shared.open(url)
            }
            return nil
        }

        @MainActor
        func measureContentHeight(in webView: WKWebView) {
            let darkFixJS = lastIsDark ? """
              try {
                const parseRGB = (c) => {
                  const m = c && c.match(/rgba?\\((\\d+),\\s*(\\d+),\\s*(\\d+)(?:,\\s*([\\d.]+))?\\)/);
                  if (!m) return null;
                  const a = m[4] !== undefined ? parseFloat(m[4]) : 1;
                  return { r: +m[1], g: +m[2], b: +m[3], a };
                };
                const lum = (c) => (0.299 * c.r + 0.587 * c.g + 0.114 * c.b) / 255;
                if (root) {
                  const nodes = root.querySelectorAll('*');
                  const limit = Math.min(nodes.length, 600);
                  for (let i = 0; i < limit; i++) {
                    const el = nodes[i];
                    const cs = getComputedStyle(el);
                    const bg = parseRGB(cs.backgroundColor);
                    const fg = parseRGB(cs.color);
                    if (bg && bg.a > 0.5 && lum(bg) > 0.72 && fg && lum(fg) > 0.65) {
                      el.style.setProperty('color', '#111827', 'important');
                    } else if ((!bg || bg.a < 0.15) && fg && lum(fg) < 0.25 && !el.closest('[bgcolor]')) {
                      el.style.setProperty('color', '#E5E7EB', 'important');
                    }
                  }
                }
              } catch (_) {}
            """ : ""
            let js = """
            (() => {
              const root = document.getElementById('__aether_root');
              \(darkFixJS)
              const rectH = root ? (root.getBoundingClientRect().height || 0) : 0;
              const rootScroll = root ? (root.scrollHeight || 0) : 0;
              const rootOffset = root ? (root.offsetHeight || 0) : 0;
              const bodyScroll = document.body ? (document.body.scrollHeight || 0) : 0;
              const docScroll = document.documentElement ? (document.documentElement.scrollHeight || 0) : 0;
              const h = Math.max(rootScroll, rootOffset, rectH, bodyScroll, docScroll);
              const docW = document.documentElement ? (document.documentElement.scrollWidth - document.documentElement.clientWidth) : 0;
              const bodyW = document.body ? (document.body.scrollWidth - document.body.clientWidth) : 0;
              return [h, docW > 2 || bodyW > 2];
            })()
            """
            webView.evaluateJavaScript(js) { result, _ in
                let arr = result as? [Any]
                let raw: CGFloat?
                if let h = arr?.first as? CGFloat {
                    raw = h
                } else if let n = arr?.first as? NSNumber {
                    raw = CGFloat(truncating: n)
                } else if let h = result as? CGFloat {
                    raw = h
                } else if let n = result as? NSNumber {
                    raw = CGFloat(truncating: n)
                } else {
                    raw = nil
                }
                let horiz = (arr?.count ?? 0) > 1 ? ((arr?[1] as? Bool) ?? false) : false
                guard let h = raw, h > 20 else { return }
                let clamped = max(120, min(ceil(h) + 24, 200_000))
                Task { @MainActor in
                    if let forwarding = webView as? ScrollForwardingWKWebView {
                        forwarding.hasHorizontalOverflow = horiz
                    }
                    if abs(clamped - self.contentHeight) > 1 {
                        self.contentHeight = clamped
                    }
                }
            }
        }

        @MainActor
        func scheduleDebouncedMeasure(in webView: WKWebView) {
            resizeMeasureTask?.cancel()
            resizeMeasureTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard let self, let webView, !Task.isCancelled else { return }
                self.measureContentHeight(in: webView)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            Task { @MainActor [weak self, weak webView] in
                guard let self, let webView else { return }
                self.pendingMeasureTask?.cancel()
                self.measureContentHeight(in: webView)
                self.pendingMeasureTask = Task { @MainActor [weak self, weak webView] in
                    for delayMs in [200_000_000 as UInt64, 400_000_000, 900_000_000] {
                        try? await Task.sleep(nanoseconds: delayMs)
                        guard let self, let webView, !Task.isCancelled else { return }
                        self.measureContentHeight(in: webView)
                    }
                }
            }
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            let disposition = sanitizer.navigationDisposition(for: navigationAction.request.url)
            switch disposition {
            case .allowInline:
                decisionHandler(.allow)
            case let .openExternally(url):
                if navigationAction.navigationType == .linkActivated {
                    NSWorkspace.shared.open(url)
                }
                decisionHandler(.cancel)
            case .block:
                decisionHandler(.cancel)
            }
        }
    }
}

@MainActor
final class AttachmentQuickLookController: NSObject, @preconcurrency QLPreviewPanelDataSource {
    static let shared = AttachmentQuickLookController()
    private var previewURL: URL?
    private var previewDir: URL?

    @discardableResult
    func preview(filename: String, data: Data) -> Bool {
        if let oldDir = previewDir {
            try? FileManager.default.removeItem(at: oldDir)
            previewDir = nil
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-quicklook/\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            let safeName = (filename as NSString).lastPathComponent
            let targetURL = tempDir.appendingPathComponent(safeName.isEmpty ? "attachment" : safeName)
            try data.write(to: targetURL, options: .atomic)
            self.previewDir = tempDir
            self.previewURL = targetURL
        } catch {
            try? FileManager.default.removeItem(at: tempDir)
            return false
        }

        if let panel = QLPreviewPanel.shared() {
            panel.dataSource = self
            panel.reloadData()
            panel.makeKeyAndOrderFront(nil)
        }
        return true
    }

    @discardableResult
    func saveWithPanel(filename: String, data: Data) -> String? {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            do {
                try data.write(to: dest, options: .atomic)
            } catch {
                return error.localizedDescription
            }
        }
        return nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}
