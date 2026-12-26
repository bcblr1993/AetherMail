import AppKit
import SwiftUI

// MARK: - Pane 3: Spacious, Borderless Reading Pane

struct ReadingPaneView: View {
    let inboxVM: InboxViewModel
    let coreClient: any CoreClientProtocol
    let keychainStore: any KeychainStoreProtocol
    let sanitizer: HTMLSanitizer
    var pushPrefs: PushPreferencesStore? = nil
    var onPreferencesChanged: (() -> Void)? = nil
    let onReply: (MessageDetail) -> Void
    let onReplyAll: (MessageDetail) -> Void
    let onForward: (MessageDetail) -> Void
    let onOpenAddAccount: () -> Void
    let onLoadDemoData: () -> Void
    var readingZoomScale: Double = 1.0
    var onZoomIn: () -> Void = {}
    var onZoomOut: () -> Void = {}
    var onZoomReset: () -> Void = {}
    @Binding var showFindBar: Bool

    init(
        inboxVM: InboxViewModel,
        coreClient: any CoreClientProtocol,
        keychainStore: any KeychainStoreProtocol,
        sanitizer: HTMLSanitizer,
        pushPrefs: PushPreferencesStore? = nil,
        onPreferencesChanged: (() -> Void)? = nil,
        onReply: @escaping (MessageDetail) -> Void,
        onReplyAll: @escaping (MessageDetail) -> Void,
        onForward: @escaping (MessageDetail) -> Void,
        onOpenAddAccount: @escaping () -> Void,
        onLoadDemoData: @escaping () -> Void,
        readingZoomScale: Double = 1.0,
        onZoomIn: @escaping () -> Void = {},
        onZoomOut: @escaping () -> Void = {},
        onZoomReset: @escaping () -> Void = {},
        showFindBar: Binding<Bool> = .constant(false)
    ) {
        self.inboxVM = inboxVM
        self.coreClient = coreClient
        self.keychainStore = keychainStore
        self.sanitizer = sanitizer
        self.pushPrefs = pushPrefs
        self.onPreferencesChanged = onPreferencesChanged
        self.onReply = onReply
        self.onReplyAll = onReplyAll
        self.onForward = onForward
        self.onOpenAddAccount = onOpenAddAccount
        self.onLoadDemoData = onLoadDemoData
        self.readingZoomScale = readingZoomScale
        self.onZoomIn = onZoomIn
        self.onZoomOut = onZoomOut
        self.onZoomReset = onZoomReset
        self._showFindBar = showFindBar
    }

    @State private var blockRemoteImages = false
    @State private var forceLightCanvas = false
    @State private var showThreadList = false
    @State private var findQuery = ""
    @State private var findTriggerToken = 0
    @State private var findBackwards = false
    @State private var findMatchFound: Bool? = nil
    @FocusState private var isFindFieldFocused: Bool
    @State private var quickReplyText = ""
    @State private var isSendingQuickReply = false
    @State private var webContentHeight: CGFloat = 320
    @State private var inlineAttachments: [InlineAttachmentPayload] = []
    @State private var cachedTrackingStrippedCount: Int = 0
    @State private var pendingUnsubscribe: UnsubscribeInfo?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            if let detail = inboxVM.selectedMessageDetail {
                readingToolbar(detail: detail)
                HairlineDivider()

                if showFindBar {
                    inMailFindBar(detail: detail)
                    HairlineDivider()
                }

                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear
                                .frame(height: 0)
                                .id("reading-pane-top")

                            VStack(alignment: .leading, spacing: 18) {
                                if inboxVM.selectedThreadMessages.count > 1 {
                                    threadConversationStrip(currentId: detail.summary.id)
                                }

                                headerBlock(detail: detail)

                                if let extraction = detail.extraction ?? inboxVM.extractionsByMessageId[detail.summary.id] {
                                    SmartExtractionBannerView(
                                        extraction: extraction,
                                        onToast: { inboxVM.toastMessage = $0 }
                                    )
                                }

                                HairlineDivider()

                                bodyContainer(detail: detail)

                                let downloadableAttachments = detail.attachments.filter { !($0.isInline && $0.contentId != nil) }
                                if !downloadableAttachments.isEmpty {
                                    HairlineDivider()
                                    attachmentsBlock(downloadableAttachments)
                                }
                            }
                            .padding(.horizontal, 26)
                            .padding(.vertical, 22)
                        }
                    }
                    .onChange(of: detail.summary.id) { _, _ in
                        webContentHeight = 320
                        inlineAttachments = []
                        forceLightCanvas = false
                        findQuery = ""
                        findMatchFound = nil
                        scrollProxy.scrollTo("reading-pane-top", anchor: .top)
                    }
                    .onChange(of: showFindBar) { _, shown in
                        if shown {
                            isFindFieldFocused = true
                        } else {
                            findQuery = ""
                            findMatchFound = nil
                        }
                    }
                    .task(id: "\(detail.summary.id)-\(blockRemoteImages)") {
                        let rawHTML = detail.sanitizedHtmlBody ?? detail.htmlBody ?? ""
                        let stripped = rawHTML.isEmpty ? 0 : sanitizer.sanitize(rawHTML, blockRemoteImages: blockRemoteImages).trackingPixelsStripped
                        cachedTrackingStrippedCount = max(Int(detail.summary.trackingPixelsStripped), stripped)
                    }
                    .task(id: detail.summary.id) {
                        webContentHeight = 320
                        inlineAttachments = []
                        scrollProxy.scrollTo("reading-pane-top", anchor: .top)
                        await loadInlineAttachments(for: detail)
                    }
                }

                HairlineDivider()
                quickReplyDock(detail: detail)
            } else if inboxVM.accounts.isEmpty && inboxVM.messages.isEmpty {
                onboardingEmptyState
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "envelope.open")
                        .font(.system(size: 30, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("选择一封邮件阅读")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .alert("确认退订此邮件列表？", isPresented: Binding(
            get: { pendingUnsubscribe != nil },
            set: { if !$0 { pendingUnsubscribe = nil } }
        )) {
            Button("取消", role: .cancel) { pendingUnsubscribe = nil }
            Button("打开退订链接") {
                if let url = pendingUnsubscribe?.primaryURL {
                    NSWorkspace.shared.open(url)
                    inboxVM.toastMessage = "已打开退订页面"
                }
                pendingUnsubscribe = nil
            }
        } message: {
            if let host = pendingUnsubscribe?.httpsURL?.host {
                Text("将在默认浏览器中打开 \(host) 的退订页面。")
            } else {
                Text("将使用邮件客户端打开该发件人的退订链接。")
            }
        }
    }

    private var onboardingEmptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray.full")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(Color.accentColor)
            Text("欢迎使用 AetherMail")
                .font(.title2.weight(.semibold))
            Text("原生、安静、本地优先的 macOS 邮件客户端")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button("添加邮箱账号", action: onOpenAddAccount)
                    .buttonStyle(.borderedProminent)
                Button("浏览示例邮件", action: onLoadDemoData)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func readingToolbar(detail: MessageDetail) -> some View {
        let strippedTotal = max(Int(detail.summary.trackingPixelsStripped), cachedTrackingStrippedCount)

        return HStack(spacing: 4) {
            toolbarIconButton(systemName: "arrowshape.turn.up.left", help: "回复 (R)") {
                onReply(detail)
            }
            toolbarIconButton(systemName: "arrowshape.turn.up.right", help: "转发") {
                onForward(detail)
            }

            Divider()
                .frame(height: 14)
                .padding(.horizontal, 4)

            toolbarIconButton(systemName: "archivebox", help: "归档 (E)") {
                Task { await inboxVM.archiveSelected() }
            }
            toolbarIconButton(systemName: "trash", help: "移入废纸篓 (⌘⌫)") {
                Task { await inboxVM.moveSelectedToTrash() }
            }
            toolbarIconButton(
                systemName: detail.summary.isStarred ? "star.fill" : "star",
                tint: detail.summary.isStarred ? .orange : nil,
                help: detail.summary.isStarred ? "取消星标" : "加星标"
            ) {
                Task { await inboxVM.toggleStarSelected() }
            }

            if inboxVM.snoozedEntriesById[detail.summary.id] != nil {
                toolbarIconButton(
                    systemName: "clock.fill",
                    tint: Color.accentColor,
                    help: "取消提醒并恢复至收件箱"
                ) {
                    Task { await inboxVM.unsnoozeMessage(id: detail.summary.id) }
                }
            } else {
                Menu {
                    ForEach(SnoozePreset.allCases, id: \.self) { preset in
                        Button(preset.title) {
                            Task { await inboxVM.snoozeMessage(id: detail.summary.id, until: preset.targetDate()) }
                        }
                    }
                } label: {
                    Image(systemName: "clock")
                        .font(.system(size: 13.5))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 26)
                        .contentShape(RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("稍后提醒")
            }

            Spacer()

            if strippedTotal > 0 {
                Image(systemName: "checkmark.shield")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .help("已自动拦截 \(strippedTotal) 个隐私追踪像素")
                    .padding(.trailing, 4)
            }

            Menu {
                Button("全部回复") { onReplyAll(detail) }
                Button(detail.summary.isRead ? "标为未读" : "标为已读") {
                    Task { await inboxVM.toggleReadSelected() }
                }
                Button("在正文中查找 (⌘F)") {
                    showFindBar = true
                    isFindFieldFocused = true
                }
                if let pushPrefs {
                    let isVip = pushPrefs.isVip(email: detail.summary.from.address)
                    Button(isVip ? "移出 VIP 发件人" : "设为 VIP 发件人") {
                        pushPrefs.toggleVip(detail.summary.from.address)
                        inboxVM.toastMessage = isVip ? "已移出 VIP 发件人" : "已设为 VIP 发件人"
                        onPreferencesChanged?()
                    }
                    if let tid = detail.summary.threadId, !tid.isEmpty {
                        let muted = pushPrefs.isThreadMuted(tid)
                        Button(muted ? "取消静音此会话" : "静音此会话推送") {
                            pushPrefs.toggleThreadMuted(tid)
                            inboxVM.toastMessage = muted ? "已恢复此会话推送" : "已静音此会话推送"
                        }
                    }
                }
                Divider()
                Toggle("屏蔽远程图片", isOn: $blockRemoteImages)
                if colorScheme == .dark && (detail.sanitizedHtmlBody ?? detail.htmlBody)?.isEmpty == false {
                    Toggle("原色查看（浅色画布）", isOn: $forceLightCanvas)
                }
                Menu("文字大小 (\(Int((readingZoomScale * 100).rounded()))%)") {
                    Button("放大 (⌘+)", action: onZoomIn)
                    Button("缩小 (⌘-)", action: onZoomOut)
                    Button("恢复默认 (⌘0)", action: onZoomReset)
                }
                Divider()
                Button("导出邮件…") {
                    exportMessage(detail)
                }
                if strippedTotal > 0 {
                    Divider()
                    Text("已自动拦截 \(strippedTotal) 个追踪像素")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("更多操作")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func toolbarIconButton(
        systemName: String,
        tint: Color? = nil,
        help: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 13.5))
                .foregroundStyle(tint ?? .secondary)
                .frame(width: 28, height: 26)
                .contentShape(RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func headerBlock(detail: MessageDetail) -> some View {
        let acc = inboxVM.accounts.first(where: { $0.id == detail.summary.accountId })
        let avatar = avatarVisuals(for: detail.summary.from)
        let toLabel = detail.summary.to.isEmpty
            ? "我"
            : detail.summary.to.map { $0.name ?? $0.address }.joined(separator: ", ")
        let ccLabel = detail.cc.isEmpty
            ? ""
            : " · 抄送 " + detail.cc.map { $0.name ?? $0.address }.joined(separator: ", ")

        return VStack(alignment: .leading, spacing: 14) {
            Text(detail.summary.subject)
                .font(.system(size: 19, weight: .semibold))
                .textSelection(.enabled)

            HStack(alignment: .center, spacing: 11) {
                ZStack {
                    Circle().fill(avatar.tint).frame(width: 34, height: 34)
                    Text(avatar.initials)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(detail.summary.from.name ?? detail.summary.from.address)
                            .font(.callout.weight(.semibold))
                        if pushPrefs?.isVip(email: detail.summary.from.address) == true {
                            Text("VIP")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        if detail.summary.from.name != nil {
                            Text(detail.summary.from.address)
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                    Text("收件人：\(toLabel)\(ccLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 12)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(detail.summary.receivedAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    HStack(spacing: 8) {
                        if let unsub = UnsubscribeParser.parse(headers: detail.headers) {
                            Button("退订") {
                                pendingUnsubscribe = unsub
                            }
                            .buttonStyle(.plain)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .underline()
                            .help("退订此发件人的订阅邮件")
                        }
                        if let acc {
                            Text(acc.displayName ?? acc.email)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func threadConversationStrip(currentId: String) -> some View {
        let items = inboxVM.selectedThreadMessages
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeOut(duration: 0.16)) {
                    showThreadList.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bubble.left.and.bubble.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("同一会话 · 共 \(items.count) 封")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: showThreadList ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showThreadList {
                VStack(spacing: 2) {
                    ForEach(items) { msg in
                        let isCurrent = msg.id == currentId
                        Button {
                            if !isCurrent {
                                Task { await inboxVM.jumpToMessage(id: msg.id) }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Circle()
                                    .fill(isCurrent ? Color.accentColor : Color.clear)
                                    .frame(width: 5, height: 5)
                                Text(msg.from.name ?? msg.from.address)
                                    .font(.caption.weight(isCurrent ? .semibold : .regular))
                                    .lineLimit(1)
                                Text(msg.snippet)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Spacer()
                                Text(relativeTimestamp(msg.receivedAt))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(
                                isCurrent ? AetherPalette.activeSurface : Color.clear,
                                in: RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                .stroke(AetherPalette.hairline, lineWidth: 0.5)
        )
    }

    private func exportMessage(_ detail: MessageDetail) {
        let panel = NSSavePanel()
        let rawName = detail.summary.subject
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let baseName = rawName.isEmpty ? "email" : String(rawName.prefix(48))
        let hasHTML = !(detail.sanitizedHtmlBody ?? detail.htmlBody ?? "").isEmpty
        panel.nameFieldStringValue = "\(baseName).\(hasHTML ? "html" : "txt")"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let dest = panel.url {
            let content: String
            if hasHTML, let html = detail.sanitizedHtmlBody ?? detail.htmlBody {
                content = SafeHTMLWebView.wrapDocument(
                    sanitizer.sanitize(html, blockRemoteImages: blockRemoteImages).html,
                    isDark: false,
                    blockRemoteImages: blockRemoteImages,
                    zoomScale: CGFloat(readingZoomScale)
                )
            } else {
                content = "Subject: \(detail.summary.subject)\nFrom: \(detail.summary.from.address)\nDate: \(detail.summary.receivedAt.formatted())\n\n\(detail.textBody ?? detail.summary.snippet)"
            }
            do {
                try content.write(to: dest, atomically: true, encoding: .utf8)
                inboxVM.toastMessage = "已导出邮件"
            } catch {
                inboxVM.errorMessage = "导出失败：\(error.localizedDescription)"
            }
        }
    }

    private func inMailFindBar(detail: MessageDetail) -> some View {
        let isHTML = !(detail.sanitizedHtmlBody ?? detail.htmlBody ?? "").isEmpty
        let plainTextMatchCount: Int? = {
            guard !isHTML else { return nil }
            let needle = findQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !needle.isEmpty else { return nil }
            let body = detail.textBody ?? detail.summary.snippet
            var count = 0
            var range = body.startIndex..<body.endIndex
            while let found = body.range(of: needle, options: [.caseInsensitive], range: range) {
                count += 1
                range = found.upperBound..<body.endIndex
            }
            return count
        }()

        return HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.caption)
                .foregroundStyle(.tertiary)
            TextField("在邮件正文中查找…", text: $findQuery)
                .textFieldStyle(.plain)
                .font(.callout)
                .focused($isFindFieldFocused)
                .onSubmit {
                    findBackwards = false
                    findTriggerToken &+= 1
                }

            if let count = plainTextMatchCount {
                Text(count == 0 ? "未找到" : "\(count) 处匹配")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(count == 0 ? .orange : .secondary)
            } else if isHTML && !findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && findMatchFound == false {
                Text("未找到")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }

            if isHTML {
                Button {
                    findBackwards = true
                    findTriggerToken &+= 1
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("上一处")

                Button {
                    findBackwards = false
                    findTriggerToken &+= 1
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(findQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .help("下一处")
            }

            Button {
                showFindBar = false
            } label: {
                Image(systemName: "xmark")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("关闭查找 (Esc)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background(AetherPalette.subtleSurface)
    }

    @ViewBuilder
    private func bodyContainer(detail: MessageDetail) -> some View {
        if let html = detail.sanitizedHtmlBody ?? detail.htmlBody, !html.isEmpty {
            SafeHTMLWebView(
                html: html,
                blockRemoteImages: blockRemoteImages,
                sanitizer: sanitizer,
                inlineAttachments: inlineAttachments,
                zoomScale: CGFloat(readingZoomScale),
                forceLightCanvas: forceLightCanvas,
                findQuery: showFindBar ? findQuery : "",
                findTriggerToken: findTriggerToken,
                findBackwards: findBackwards,
                onFindResult: { found in findMatchFound = found },
                contentHeight: $webContentHeight
            )
            .frame(height: webContentHeight)
            .padding(forceLightCanvas ? 16 : 0)
            .background(
                forceLightCanvas ? Color.white : Color.clear,
                in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
            )
        } else {
            Text(detail.textBody ?? detail.summary.snippet)
                .font(.system(size: 13.5 * readingZoomScale))
                .lineSpacing(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
        }
    }

    private func loadInlineAttachments(for detail: MessageDetail) async {
        let inlineMetas = detail.attachments.filter { $0.contentId != nil }
        guard !inlineMetas.isEmpty else {
            inlineAttachments = []
            return
        }
        var loaded: [InlineAttachmentPayload] = []
        for meta in inlineMetas {
            guard let cid = meta.contentId else { continue }
            if let payload = try? await coreClient.getAttachmentBytes(attachmentId: meta.id) {
                loaded.append(InlineAttachmentPayload(
                    contentId: cid,
                    contentType: payload.contentType,
                    dataBase64: payload.dataBase64
                ))
            }
        }
        inlineAttachments = loaded
    }

    private func attachmentsBlock(_ attachments: [AttachmentMeta]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("附件 (\(attachments.count))")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(attachments) { att in
                        HStack(spacing: 6) {
                            Button {
                                Task {
                                    if let payload = try? await coreClient.getAttachmentBytes(attachmentId: att.id),
                                       let data = Data(base64Encoded: payload.dataBase64) {
                                        if !AttachmentQuickLookController.shared.preview(filename: att.filename, data: data) {
                                            inboxVM.errorMessage = "无法预览附件：\(att.filename)"
                                        }
                                    } else {
                                        inboxVM.errorMessage = "无法读取附件：\(att.filename)"
                                    }
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "doc")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    Text(att.filename)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(att.sizeBytes), countStyle: .file))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button {
                                Task {
                                    if let payload = try? await coreClient.getAttachmentBytes(attachmentId: att.id),
                                       let data = Data(base64Encoded: payload.dataBase64) {
                                        if let errMsg = AttachmentQuickLookController.shared.saveWithPanel(filename: att.filename, data: data) {
                                            inboxVM.errorMessage = "保存附件失败：\(errMsg)"
                                        }
                                    } else {
                                        inboxVM.errorMessage = "无法保存附件：\(att.filename)"
                                    }
                                }
                            } label: {
                                Image(systemName: "arrow.down.circle")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .padding(2)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("另存为…")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous)
                                .stroke(AetherPalette.hairline, lineWidth: 0.5)
                        )
                    }
                }
            }
        }
    }

    private func quickReplyDock(detail: MessageDetail) -> some View {
        HStack(spacing: 8) {
            TextField("快速回复…", text: $quickReplyText)
                .textFieldStyle(.plain)
                .font(.callout)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous)
                        .stroke(AetherPalette.hairline, lineWidth: 0.5)
                )
                .disabled(isSendingQuickReply)
                .onSubmit { sendQuickReply(detail: detail) }

            Button(isSendingQuickReply ? "发送中…" : "发送") {
                sendQuickReply(detail: detail)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .disabled(isSendingQuickReply || quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private func sendQuickReply(detail: MessageDetail) {
        guard !isSendingQuickReply else { return }
        let trimmed = quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSendingQuickReply = true

        let replyTarget = detail.replyTo.first ?? detail.summary.from
        let compose = ComposeMessage(
            accountId: detail.summary.accountId,
            to: [replyTarget],
            subject: detail.summary.subject.lowercased().hasPrefix("re:") ? detail.summary.subject : "Re: \(detail.summary.subject)",
            textBody: trimmed,
            inReplyTo: detail.summary.messageIdHeader
        )
        let acc = inboxVM.accounts.first(where: { $0.id == detail.summary.accountId })
        let accEmail = acc?.email ?? detail.summary.accountId
        let ks = keychainStore
        Task {
            defer { isSendingQuickReply = false }
            do {
                let creds: CredentialPayload
                if acc?.authKind == .oauth2Pkce {
                    guard let tokens = try ks.loadOAuthTokens(accountId: detail.summary.accountId) else {
                        inboxVM.errorMessage = "发件账号 \(accEmail) 的 OAuth2 授权凭据缺失，请重新授权"
                        return
                    }
                    creds = .oauth2(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt, scope: tokens.scope)
                } else {
                    guard let pwd = try ks.loadPassword(accountId: detail.summary.accountId), !pwd.isEmpty else {
                        inboxVM.errorMessage = "发件账号 \(accEmail) 缺少钥匙串凭据，请重新接入"
                        return
                    }
                    creds = .password(username: accEmail, secret: pwd)
                }
                try await coreClient.sendMessage(compose, credentials: creds, localRef: UUID().uuidString)
                quickReplyText = ""
                inboxVM.toastMessage = "回复已发送"
            } catch {
                let friendly = FriendlyErrorTranslator.translate(error, provider: acc?.provider ?? .customImap).summary
                inboxVM.errorMessage = "回复发送失败：\(friendly)"
            }
        }
    }
}

// MARK: - Compact Single-Row Smart Extraction Banner

struct SmartExtractionBannerView: View {
    let extraction: ExtractionResult
    let onToast: (String) -> Void

    var body: some View {
        switch extraction.data {
        case let .otp(otp):
            HStack(spacing: 12) {
                Image(systemName: "key.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(otp.code)
                        .font(.system(size: 18, weight: .semibold, design: .monospaced))
                        .tracking(2)
                        .textSelection(.enabled)
                    if let svc = otp.serviceName {
                        Text("\(svc) 验证码")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(otp.code, forType: .string)
                    onToast("已复制验证码 \(otp.code)")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                    .stroke(AetherPalette.hairline, lineWidth: 0.5)
            )

        case let .bill(bill):
            HStack(spacing: 12) {
                Image(systemName: "doc.text.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)

                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("\(currencySymbol(for: bill.currency))\(bill.amount)")
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    Text(bill.merchant ?? "账单")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let due = bill.dueDate {
                        Text("· 到期 \(due)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                Button("复制金额") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bill.amount, forType: .string)
                    onToast("已复制金额 \(bill.amount)")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                    .stroke(AetherPalette.hairline, lineWidth: 0.5)
            )

        case let .logistics(log):
            let statusStr = log.status ?? "运输中"
            let progress: Double = {
                let s = statusStr.lowercased()
                if s.contains("签收") || s.contains("送达") || s.contains("delivered") { return 1.0 }
                if s.contains("派送") || s.contains("out for") { return 0.85 }
                if s.contains("运输") || s.contains("转运") || s.contains("到达") || s.contains("transit") { return 0.55 }
                return 0.25
            }()
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(Color.accentColor)
                    Text("\(log.carrier ?? "物流") · \(statusStr)")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(log.trackingNumber)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button("复制单号") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(log.trackingNumber, forType: .string)
                        onToast("已复制运单号")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                ProgressView(value: progress)
                    .tint(Color.accentColor)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                    .stroke(AetherPalette.hairline, lineWidth: 0.5)
            )
        }
    }
}
