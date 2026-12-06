import AppKit
import QuickLookUI
import SwiftUI
import WebKit

final class ScrollForwardingWKWebView: WKWebView {
    var onWidthChanged: (() -> Void)?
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
        if dx > dy * 1.5 && dx > 0.5 {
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
        let sanitized = sanitizer.sanitize(html, blockRemoteImages: blockRemoteImages)
        let resolvedHTML = sanitizer.resolveInlineCIDs(in: sanitized.html, attachments: inlineAttachments)
        let isDark = colorScheme == .dark
        let wrapped = Self.wrapDocument(resolvedHTML, isDark: isDark, blockRemoteImages: blockRemoteImages)
        if context.coordinator.lastLoadedHTML != wrapped {
            context.coordinator.lastLoadedHTML = wrapped
            webView.loadHTMLString(wrapped, baseURL: nil)
        }
    }

    static func wrapDocument(_ bodyHTML: String, isDark: Bool, blockRemoteImages: Bool) -> String {
        let textColor = isDark ? "#E5E7EB" : "#111827"
        let mutedColor = isDark ? "#9CA3AF" : "#6B7280"
        let borderColor = isDark ? "rgba(255,255,255,0.12)" : "rgba(0,0,0,0.1)"
        let linkColor = isDark ? "#60A5FA" : "#2563EB"
        let imgPolicy = blockRemoteImages ? "cid: data:" : "cid: https: http: data:"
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
              overflow-y: hidden;
              overflow-x: auto;
              font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", sans-serif;
              font-size: 13.5px;
              line-height: 1.65;
              color: \(textColor);
              background: transparent;
              word-break: break-word;
            }
            #__aether_root {
              padding: 4px 2px 16px 2px;
              box-sizing: border-box;
              width: 100%;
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
            table { max-width: 100%; border-collapse: collapse; }
            img { max-width: 100%; height: auto; border-radius: 8px; }
          </style>
        </head>
        <body><div id="__aether_root">\(bodyHTML)</div></body>
        </html>
        """
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let sanitizer: HTMLSanitizer
        @Binding var contentHeight: CGFloat
        var lastLoadedHTML: String = ""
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
            let js = """
            (() => {
              const root = document.getElementById('__aether_root');
              if (!root) return Math.max(document.body ? document.body.scrollHeight : 0, 120);
              const rectH = root.getBoundingClientRect().height || 0;
              return Math.max(root.scrollHeight || 0, root.offsetHeight || 0, rectH);
            })()
            """
            webView.evaluateJavaScript(js) { result, _ in
                let raw: CGFloat?
                if let h = result as? CGFloat {
                    raw = h
                } else if let n = result as? NSNumber {
                    raw = CGFloat(truncating: n)
                } else {
                    raw = nil
                }
                guard let h = raw, h > 20 else { return }
                let clamped = max(120, min(ceil(h) + 24, 40_000))
                Task { @MainActor in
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

    func preview(filename: String, data: Data) {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aethermail-quicklook", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let safeName = (filename as NSString).lastPathComponent
        let targetURL = tempDir.appendingPathComponent(safeName.isEmpty ? "attachment" : safeName)
        try? data.write(to: targetURL)
        self.previewURL = targetURL

        if let panel = QLPreviewPanel.shared() {
            panel.dataSource = self
            panel.reloadData()
            panel.makeKeyAndOrderFront(nil)
        }
    }

    func saveWithPanel(filename: String, data: Data) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = filename
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            try? data.write(to: dest)
        }
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}
