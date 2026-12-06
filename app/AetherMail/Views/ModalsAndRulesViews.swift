import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Cmd+K Instant Search Modal

struct SearchModalView: View {
    @Bindable var searchVM: SearchViewModel
    let accounts: [AccountConfig]
    let onSelectMessage: (String) async -> Void

    @FocusState private var isInputFocused: Bool
    @State private var highlightedIndex: Int = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { searchVM.close() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.accentColor)
                    TextField("搜索主题、正文、发件人、单号、发票…（支持 from: / has:attachment / is:unread）", text: Binding(
                        get: { searchVM.query },
                        set: { searchVM.updateQuery($0) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($isInputFocused)
                    .onSubmit {
                        if searchVM.results.indices.contains(highlightedIndex) {
                            let hit = searchVM.results[highlightedIndex]
                            Task { await searchVM.selectResult(hit, onJump: onSelectMessage) }
                        } else {
                            Task { await searchVM.executeSearchNow() }
                        }
                    }

                    if !searchVM.query.isEmpty {
                        Button {
                            searchVM.clearQuery()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("清空搜索")
                    }

                    Text("\(searchVM.tookMs) ms")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.green)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                    Button("ESC") { searchVM.close() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                .padding(14)

                Divider()

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Text("快捷试搜：")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        ForEach(SearchViewModel.suggestedChips, id: \.self) { chip in
                            Button(chip) {
                                searchVM.insertSyntaxChip(chip)
                                Task { await searchVM.executeSearchNow() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                if let err = searchVM.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(12)
                    .background(Color.orange.opacity(0.08))
                }

                if searchVM.results.isEmpty {
                    VStack(spacing: 8) {
                        Text(searchVM.query.isEmpty ? "输入关键词开始极速全文检索" : "未找到匹配「\(searchVM.query)」的邮件")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    ScrollViewReader { hitProxy in
                        ScrollView {
                            LazyVStack(spacing: 4) {
                                ForEach(Array(searchVM.results.enumerated()), id: \.element.id) { idx, hit in
                                    Button {
                                        Task {
                                            await searchVM.selectResult(hit, onJump: onSelectMessage)
                                        }
                                    } label: {
                                        SearchHitRow(
                                            hit: hit,
                                            providerColor: accounts.first(where: { $0.id == hit.message.accountId })?.provider.badgeColor ?? .gray,
                                            isHighlighted: idx == highlightedIndex
                                        )
                                    }
                                    .id(idx)
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(8)
                        }
                        .frame(maxHeight: 340)
                        .onChange(of: highlightedIndex) { _, newIdx in
                            withAnimation(.easeInOut(duration: 0.1)) {
                                hitProxy.scrollTo(newIdx)
                            }
                        }
                    }
                }

                Divider()

                HStack {
                    Text("Tantivy + jieba-rs 中文分词引擎 · 命中 \(searchVM.totalHits) 封")
                    Spacer()
                    Text("↑ ↓ 切换 · Return 跳转 · Esc 关闭")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
            }
            .frame(width: 640)
            .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.primary.opacity(0.14)))
            .shadow(radius: 28)
            .padding(.top, 56)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        .onChange(of: searchVM.results.count) { _, _ in
            highlightedIndex = 0
        }
        .onKeyPress(.downArrow) {
            if !searchVM.results.isEmpty {
                highlightedIndex = min(searchVM.results.count - 1, highlightedIndex + 1)
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !searchVM.results.isEmpty {
                highlightedIndex = max(0, highlightedIndex - 1)
            }
            return .handled
        }
        .onAppear {
            isInputFocused = true
            if !searchVM.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Task { await searchVM.executeSearchNow() }
            }
        }
    }
}

private struct SearchHitRow: View {
    let hit: SearchHit
    let providerColor: Color
    let isHighlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(providerColor).frame(width: 7, height: 7)
                Text(hit.message.from.name ?? hit.message.from.address)
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(hit.message.receivedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text(highlightedAttributedString(hit.highlightedSubject ?? hit.message.subject))
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Text(highlightedAttributedString(hit.highlightedSnippet))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isHighlighted
                ? Color.accentColor.opacity(0.14)
                : Color(nsColor: .controlBackgroundColor).opacity(0.6),
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isHighlighted ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    private func highlightedAttributedString(_ raw: String) -> AttributedString {
        var result = AttributedString()
        var remaining = raw[...]
        while let start = remaining.range(of: "<mark>") {
            let prefix = String(remaining[..<start.lowerBound])
            result.append(AttributedString(prefix))
            let afterStart = remaining[start.upperBound...]
            if let end = afterStart.range(of: "</mark>") {
                var marked = AttributedString(String(afterStart[..<end.lowerBound]))
                marked.backgroundColor = .yellow.opacity(0.35)
                marked.inlinePresentationIntent = .stronglyEmphasized
                result.append(marked)
                remaining = afterStart[end.upperBound...]
            } else {
                result.append(AttributedString(String(afterStart)))
                remaining = ""[...]
                break
            }
        }
        if !remaining.isEmpty {
            result.append(AttributedString(String(remaining)))
        }
        return result
    }
}

// MARK: - Add Account Modal (Smart Aggregation Wizard)

struct AddAccountModalView: View {
    @Binding var isPresented: Bool
    let coreClient: any CoreClientProtocol
    let keychainStore: any KeychainStoreProtocol
    let avatarService: AccountAvatarService?
    let existingAccounts: [AccountConfig]
    let onAccountAdded: () async -> Void
    let onLoadDemoData: (() -> Void)?

    enum WizardStep: Equatable {
        case hub
        case connect(provider: ProviderKind, brandName: String)
        case connectedSuccess(email: String, provider: ProviderKind, brandName: String)
    }

    enum AuthMode: String, CaseIterable {
        case appPassword = "授权码 / 应用密码"
        case browserPkce = "浏览器 OAuth2 授权"
        case manualToken = "手动粘贴 Token"
    }

    private let discoveryService = LocalMailDiscoveryService()
    private let clientIdStore = OAuthClientIdStore()

    @State private var step: WizardStep = .hub
    @State private var quickEmailInput = ""
    @State private var discoveredAccounts: [DiscoveredEmailAccount] = []
    @State private var newlyConnected: [AccountConfig] = []

    @State private var email = ""
    @State private var displayName = ""
    @State private var secret = ""
    @State private var oauthClientId = ""
    @State private var authMode: AuthMode = .appPassword
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var imapTls: TlsMode = .implicitTls
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var smtpTls: TlsMode = .implicitTls
    @State private var showAdvanced = false

    @State private var clipboardCandidate: String?
    @State private var isSubmitting = false
    @State private var progressStage: String?
    @State private var errorSummary: String?
    @State private var errorHint: String?
    @State private var activeOAuthServer: OAuthLoopbackServer?
    @State private var connectTask: Task<Void, Never>?

    private let quickProviders: [(ProviderKind, String, String)] = [
        (.gmail, "Gmail", "应用密码 / OAuth2"),
        (.outlook, "Outlook / 365", "应用密码 / OAuth2"),
        (.qq, "QQ 邮箱", "16 位授权码直连"),
        (.netease163, "网易 163 / 126", "IMAP ID 自动兼容"),
        (.icloud, "iCloud 邮箱", "App 专用密码"),
        (.customImap, "企业邮 / IMAP", "域名自动探测配置")
    ]

    init(
        isPresented: Binding<Bool>,
        coreClient: any CoreClientProtocol,
        keychainStore: any KeychainStoreProtocol,
        avatarService: AccountAvatarService? = nil,
        existingAccounts: [AccountConfig] = [],
        onAccountAdded: @escaping () async -> Void,
        onLoadDemoData: (() -> Void)? = nil
    ) {
        self._isPresented = isPresented
        self.coreClient = coreClient
        self.keychainStore = keychainStore
        self.avatarService = avatarService
        self.existingAccounts = existingAccounts
        self.onAccountAdded = onAccountAdded
        self.onLoadDemoData = onLoadDemoData
    }

    private var allConnectedAccounts: [AccountConfig] {
        var combined = existingAccounts
        let existingIds = Set(combined.map { $0.email.lowercased() })
        for acc in newlyConnected where !existingIds.contains(acc.email.lowercased()) {
            combined.append(acc)
        }
        return combined
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            wizardHeader

            if !allConnectedAccounts.isEmpty {
                connectedStrip
            }

            Divider()

            switch step {
            case .hub:
                hubView
            case let .connect(provider, brandName):
                connectView(provider: provider, brandName: brandName)
            case let .connectedSuccess(addedEmail, provider, brandName):
                successView(addedEmail: addedEmail, provider: provider, brandName: brandName)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            refreshLocalDiscovery()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if case let .connect(provider, _) = step {
                checkClipboardForCode(provider: provider)
            }
        }
    }

    private var wizardHeader: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 3) {
                Text("快速聚合你的所有邮箱")
                    .font(.headline)
                Text("输入邮箱自动匹配服务器，所有密码仅加密存放在 macOS 钥匙串，100% 本地直连同步")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("✕") {
                cancelPendingConnect()
                isPresented = false
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    private var connectedStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Text("已接入 (\(allConnectedAccounts.count))：")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                ForEach(allConnectedAccounts) { acc in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(acc.provider.badgeColor)
                            .frame(width: 7, height: 7)
                        Text(acc.email)
                            .font(.caption)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.green.opacity(0.10), in: Capsule())
                }
            }
        }
    }

    // MARK: - Step 1: Aggregation Hub

    private var hubView: some View {
        let liveDetection = EmailProviderDetector.isValidEmail(quickEmailInput)
            ? EmailProviderDetector.detect(email: quickEmailInput)
            : nil

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("① 输入任意邮箱地址，立即自动识别配置")
                    .font(.callout.weight(.semibold))
                HStack(spacing: 8) {
                    Image(systemName: "envelope.badge.shield.half.filled")
                        .foregroundStyle(Color.accentColor)
                    TextField("输入任意邮箱地址（支持 Gmail / QQ / Outlook / 163 / 企业邮）", text: $quickEmailInput)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .onSubmit {
                            if EmailProviderDetector.isValidEmail(quickEmailInput) {
                                enterConnectFlow(withEmail: quickEmailInput)
                            }
                        }
                    Button("下一步 →") {
                        enterConnectFlow(withEmail: quickEmailInput)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!EmailProviderDetector.isValidEmail(quickEmailInput))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.35)))

                if let detection = liveDetection {
                    HStack(spacing: 6) {
                        Circle().fill(detection.provider.badgeColor).frame(width: 7, height: 7)
                        Text("已自动识别为「\(detection.brandName)」· 已自动补全服务器配置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("② 本机发现的邮箱地址（只读扫描地址，不读取密码）", systemImage: "macbook.and.iphone")
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button("重新扫描本机") {
                        refreshLocalDiscovery()
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }

                if discoveredAccounts.isEmpty {
                    Text("未从 Git / Apple / Mail 配置中扫描到其他邮箱，可在上方直接输入或下方选择服务商。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                } else {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(discoveredAccounts) { item in
                                Button {
                                    enterConnectFlow(withEmail: item.email)
                                } label: {
                                    HStack(spacing: 8) {
                                        Circle()
                                            .fill(item.provider.badgeColor)
                                            .frame(width: 8, height: 8)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(item.email)
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            Text("\(item.displayName) · \(item.sourceLabel)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                        if item.alreadyConnected || allConnectedAccounts.contains(where: { $0.email.caseInsensitiveCompare(item.email) == .orderedSame }) {
                                            Text("已接入")
                                                .font(.caption2)
                                                .foregroundStyle(.green)
                                        } else {
                                            Image(systemName: "plus.circle.fill")
                                                .foregroundStyle(Color.accentColor)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.10)))
                                    .contentShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("③ 或直接选择邮箱服务商")
                    .font(.callout.weight(.semibold))

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(quickProviders, id: \.0) { item in
                        Button {
                            enterConnectFlow(provider: item.0, brandName: item.1)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Circle().fill(item.0.badgeColor).frame(width: 8, height: 8)
                                    Text(item.1)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                }
                                Text(item.2)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
                            .contentShape(RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Divider()

            HStack {
                if allConnectedAccounts.isEmpty, let onLoadDemoData {
                    Button("先看演示数据体验一下") {
                        onLoadDemoData()
                    }
                    .buttonStyle(.bordered)
                }
                Spacer()
                if allConnectedAccounts.isEmpty {
                    Button("稍后再说") { isPresented = false }
                        .buttonStyle(.bordered)
                } else {
                    Button("完成，进入收件箱（共 \(allConnectedAccounts.count) 个邮箱）") {
                        isPresented = false
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
    }

    // MARK: - Step 2: Guided Connect Flow

    private func connectView(provider: ProviderKind, brandName: String) -> some View {
        let guide = ProviderSetupGuide.guide(for: provider, brandName: brandName)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("← 返回聚合向导") {
                    cancelPendingConnect()
                    step = .hub
                    clearErrors()
                }
                .buttonStyle(.borderless)
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(provider.badgeColor).frame(width: 8, height: 8)
                    Text(brandName)
                        .font(.callout.weight(.semibold))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField("邮箱地址（例如 name@example.com）", text: $email)
                    .textFieldStyle(.roundedBorder)
                TextField("显示名称（发件人署名，默认自动填充）", text: $displayName)
                    .textFieldStyle(.roundedBorder)
            }

            // 3-step visual setup card
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(guide.title)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    if let url = guide.helpURL {
                        Button(guide.helpButtonTitle) {
                            NSWorkspace.shared.open(url)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                ForEach(Array(guide.steps.enumerated()), id: \.offset) { idx, line in
                    Text("\(idx + 1). \(line)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(0.18)))

            if authMode == .appPassword {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SecureField(guide.passwordPlaceholder, text: $secret)
                            .textFieldStyle(.roundedBorder)
                        Button("检测剪贴板") {
                            checkClipboardForCode(provider: provider, forcePasteWhenValid: true)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    if let candidate = clipboardCandidate, candidate != secret {
                        Button {
                            secret = candidate
                            clipboardCandidate = nil
                        } label: {
                            Label("检测到剪贴板中的授权码 · 点击一键填入", systemImage: "sparkles")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .tint(.green)
                        .controlSize(.small)
                    }
                }
            } else if authMode == .browserPkce {
                VStack(alignment: .leading, spacing: 6) {
                    TextField("OAuth2 Client ID（输入一次后将自动记住）", text: $oauthClientId)
                        .textFieldStyle(.roundedBorder)
                    Text("点击下方按钮后将拉起默认浏览器完成授权，并自动读取你的邮箱地址与姓名，无需手动填写。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                SecureField("OAuth2 Access Token", text: $secret)
                    .textFieldStyle(.roundedBorder)
            }

            DisclosureGroup("高级选项：OAuth2 浏览器授权 / 自定义 IMAP 服务器", isExpanded: $showAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    if provider == .gmail || provider == .outlook {
                        Picker("认证方式", selection: $authMode) {
                            ForEach(AuthMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                    }

                    HStack {
                        TextField("IMAP 主机（留空用预设）", text: $imapHost).textFieldStyle(.roundedBorder)
                        TextField("端口", text: $imapPort).textFieldStyle(.roundedBorder).frame(width: 68)
                        Picker("", selection: $imapTls) {
                            Text("SSL").tag(TlsMode.implicitTls)
                            Text("STARTTLS").tag(TlsMode.startTls)
                        }
                        .labelsHidden()
                        .frame(width: 96)
                    }
                    HStack {
                        TextField("SMTP 主机（留空用预设）", text: $smtpHost).textFieldStyle(.roundedBorder)
                        TextField("端口", text: $smtpPort).textFieldStyle(.roundedBorder).frame(width: 68)
                        Picker("", selection: $smtpTls) {
                            Text("SSL").tag(TlsMode.implicitTls)
                            Text("STARTTLS").tag(TlsMode.startTls)
                        }
                        .labelsHidden()
                        .frame(width: 96)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)

            if let errorSummary {
                VStack(alignment: .leading, spacing: 3) {
                    Label(errorSummary, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    if let errorHint {
                        Text(errorHint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
            }

            HStack {
                if isSubmitting, let progressStage {
                    ProgressView().controlSize(.small)
                    Text(progressStage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isSubmitting {
                    Button("取消") {
                        cancelPendingConnect()
                    }
                    .buttonStyle(.bordered)
                }
                Button(authMode == .browserPkce ? "打开浏览器授权并接入" : "验证连接并开始收信") {
                    connectTask?.cancel()
                    connectTask = Task { await saveAndSyncAccount(provider: provider, brandName: brandName) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSubmitting || !canSubmit(provider: provider))
            }
        }
    }

    // MARK: - Step 3: Success & Batch Loop

    private func successView(addedEmail: String, provider: ProviderKind, brandName: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.seal.fill")
                .font(.system(size: 40))
                .foregroundStyle(.green)

            VStack(spacing: 4) {
                Text("\(addedEmail) 已接入统一收件箱")
                    .font(.title3.weight(.semibold))
                Text("\(brandName) · 首轮收信与智能提取已启动")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 12) {
                Button("+ 继续添加下一个邮箱") {
                    quickEmailInput = ""
                    clearErrors()
                    refreshLocalDiscovery()
                    step = .hub
                }
                .buttonStyle(.bordered)

                Button("完成，进入收件箱") {
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    // MARK: - Actions & Helpers

    private func refreshLocalDiscovery() {
        let connected = allConnectedAccounts.map(\.email)
        discoveredAccounts = discoveryService.discoverAccounts(existingEmails: connected)
    }

    private func enterConnectFlow(withEmail rawEmail: String) {
        let trimmed = rawEmail.trimmingCharacters(in: .whitespacesAndNewlines)
        let detection = EmailProviderDetector.detect(email: trimmed)
        enterConnectFlow(provider: detection.provider, brandName: detection.brandName, presetEmail: trimmed, detection: detection)
    }

    private func enterConnectFlow(
        provider: ProviderKind,
        brandName: String,
        presetEmail: String = "",
        detection: ProviderDetectionResult? = nil
    ) {
        clearErrors()
        email = presetEmail
        displayName = brandName
        secret = ""
        clipboardCandidate = nil
        authMode = .appPassword
        showAdvanced = (provider == .customImap && !(detection?.isRecognizedDomain ?? false))
        oauthClientId = clientIdStore.clientId(for: provider)

        if let det = detection {
            imapHost = det.imap?.host ?? ""
            imapPort = det.imap.map { String($0.port) } ?? "993"
            imapTls = det.imap?.tls ?? .implicitTls
            smtpHost = det.smtp?.host ?? ""
            smtpPort = det.smtp.map { String($0.port) } ?? "465"
            smtpTls = det.smtp?.tls ?? .implicitTls
        } else {
            imapHost = ""
            imapPort = "993"
            imapTls = .implicitTls
            smtpHost = ""
            smtpPort = "465"
            smtpTls = .implicitTls
        }

        step = .connect(provider: provider, brandName: brandName)
        checkClipboardForCode(provider: provider)
    }

    private func checkClipboardForCode(provider: ProviderKind, forcePasteWhenValid: Bool = false) {
        let pbText = NSPasteboard.general.string(forType: .string)
        let candidate = ClipboardCodeDetector.detectAppPasswordCandidate(from: pbText, provider: provider)
        clipboardCandidate = candidate
        if forcePasteWhenValid, let candidate {
            secret = candidate
            clipboardCandidate = nil
        }
    }

    private func clearErrors() {
        errorSummary = nil
        errorHint = nil
        progressStage = nil
    }

    private func cancelPendingConnect() {
        activeOAuthServer?.cancel()
        activeOAuthServer = nil
        connectTask?.cancel()
        connectTask = nil
        isSubmitting = false
        progressStage = nil
    }

    private func canSubmit(provider: ProviderKind) -> Bool {
        if authMode == .browserPkce {
            return !oauthClientId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let hasEmail = !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if !hasEmail { return false }
        return !secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func saveAndSyncAccount(provider: ProviderKind, brandName: String) async {
        isSubmitting = true
        clearErrors()
        defer {
            isSubmitting = false
            progressStage = nil
        }

        var resolvedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        var resolvedDisplayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountId = "acc-\(provider.rawValue)-\(UUID().uuidString.prefix(8))"

        let useOAuth = (provider == .gmail || provider == .outlook) && authMode != .appPassword
        let authKind: AuthKind = useOAuth ? .oauth2Pkce : .appPassword

        if !resolvedEmail.isEmpty && allConnectedAccounts.contains(where: { $0.email.caseInsensitiveCompare(resolvedEmail) == .orderedSame }) {
            errorSummary = "该邮箱（\(resolvedEmail)）已经接入过"
            errorHint = "你可以在左侧边栏右键该邮箱进行「立即同步」或「重命名」。"
            return
        }

        let cleanImapHost = imapHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSmtpHost = smtpHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let imapEndpoint: ServerEndpoint? = !cleanImapHost.isEmpty
            ? ServerEndpoint(host: cleanImapHost, port: UInt16(imapPort) ?? 993, tls: imapTls)
            : nil
        let smtpEndpoint: ServerEndpoint? = !cleanSmtpHost.isEmpty
            ? ServerEndpoint(host: cleanSmtpHost, port: UInt16(smtpPort) ?? 465, tls: smtpTls)
            : nil

        do {
            let credentials: CredentialPayload
            if useOAuth && authMode == .browserPkce {
                let cid = oauthClientId.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cid.isEmpty else {
                    errorSummary = "请填写 OAuth2 Client ID"
                    errorHint = "若暂未申请 OAuth2 Client ID，可直接关闭高级选项，使用上方的「授权码 / 应用密码」接入。"
                    return
                }
                clientIdStore.saveClientId(cid, for: provider)
                progressStage = "① 正在拉起浏览器完成 OAuth2 授权…"

                let server = try await OAuthLoopbackServer()
                activeOAuthServer = server
                defer {
                    if activeOAuthServer === server {
                        activeOAuthServer = nil
                    }
                }
                let begin = try await coreClient.beginOAuth2Pkce(
                    provider: provider,
                    clientId: cid,
                    redirectUri: server.redirectURI,
                    authUrlOverride: nil
                )
                if let authURL = URL(string: begin.authorizationUrl) {
                    NSWorkspace.shared.open(authURL)
                }
                let callback = try await server.waitForCallback(timeoutSeconds: 180)
                guard let returnedState = callback.state, returnedState == begin.state else {
                    errorSummary = "OAuth2 授权状态校验失败"
                    errorHint = "回调的 state 缺失或与发起请求不匹配，请重新发起浏览器授权。"
                    return
                }
                let tokenRes = try await coreClient.completeOAuth2Pkce(
                    provider: provider,
                    clientId: cid,
                    code: callback.code,
                    codeVerifier: begin.codeVerifier,
                    redirectUri: server.redirectURI,
                    tokenUrlOverride: nil
                )
                var savedCustomAvatar = false
                if let profile = await OAuthProfileFetcher.fetchUserInfo(accessToken: tokenRes.accessToken, provider: provider) {
                    if resolvedEmail.isEmpty {
                        resolvedEmail = profile.email
                    }
                    if resolvedDisplayName.isEmpty || resolvedDisplayName == brandName {
                        resolvedDisplayName = profile.displayName ?? brandName
                    }
                    if let pic = profile.pictureURL {
                        avatarService?.saveCustomAvatarURL(pic, forAccountId: accountId)
                        savedCustomAvatar = true
                    }
                }
                guard !resolvedEmail.isEmpty else {
                    if savedCustomAvatar { avatarService?.removeAvatarCache(forAccountId: accountId) }
                    errorSummary = "未能自动读取邮箱地址"
                    errorHint = "请在上方手动填写你的邮箱地址后再试。"
                    return
                }
                if allConnectedAccounts.contains(where: { $0.email.caseInsensitiveCompare(resolvedEmail) == .orderedSame }) {
                    if savedCustomAvatar { avatarService?.removeAvatarCache(forAccountId: accountId) }
                    errorSummary = "该邮箱（\(resolvedEmail)）已经接入过"
                    errorHint = "如需重命名，可在左侧边栏右键该邮箱选择「重命名邮箱…」。"
                    return
                }
                try keychainStore.saveOAuthTokens(
                    OAuthTokens(
                        accessToken: tokenRes.accessToken,
                        refreshToken: tokenRes.refreshToken,
                        expiresAt: tokenRes.expiresAt,
                        scope: tokenRes.scope
                    ),
                    accountId: accountId
                )
                credentials = .oauth2(
                    accessToken: tokenRes.accessToken,
                    refreshToken: tokenRes.refreshToken,
                    expiresAt: tokenRes.expiresAt,
                    scope: tokenRes.scope
                )
            } else if useOAuth {
                let token = secret.trimmingCharacters(in: .whitespacesAndNewlines)
                try keychainStore.saveOAuthTokens(OAuthTokens(accessToken: token), accountId: accountId)
                credentials = .oauth2(accessToken: token, refreshToken: nil, expiresAt: nil, scope: nil)
            } else {
                let normalized = ClipboardCodeDetector.normalizeAppPassword(secret, provider: provider)
                try keychainStore.savePassword(normalized, accountId: accountId)
                credentials = .password(username: resolvedEmail, secret: normalized)
            }

            let config = AccountConfig(
                id: accountId,
                email: resolvedEmail,
                displayName: resolvedDisplayName.isEmpty ? brandName : resolvedDisplayName,
                provider: provider,
                authKind: authKind,
                imap: imapEndpoint,
                smtp: smtpEndpoint,
                oauthClientId: oauthClientId.isEmpty ? nil : oauthClientId
            )

            progressStage = "② 正在验证邮箱服务器与收信状态…"
            let saved = try await coreClient.upsertAccount(config)
            do {
                try await coreClient.syncAccount(accountId: accountId, credentials: credentials, fullSync: true)
            } catch {
                // Roll back failed connection so user doesn't end up with broken zombie accounts.
                try? await coreClient.deleteAccount(accountId: accountId)
                try? keychainStore.deleteCredential(accountId: accountId)
                avatarService?.removeAvatarCache(forAccountId: accountId)
                throw error
            }

            progressStage = "③ 已同步最新邮件，正在更新收件箱…"
            newlyConnected.append(saved)
            await onAccountAdded()
            refreshLocalDiscovery()
            step = .connectedSuccess(email: resolvedEmail, provider: provider, brandName: brandName)
        } catch {
            let translated = FriendlyErrorTranslator.translate(error, provider: provider)
            errorSummary = translated.summary
            errorHint = translated.hint
        }
    }
}

// MARK: - Compose Modal

struct ComposeModalView: View {
    @Bindable var composeVM: ComposeViewModel
    let keychainStore: any KeychainStoreProtocol

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("新邮件")
                    .font(.headline)
                Spacer()
                Button("✕") { composeVM.closeAndPreserveDraftIfNeeded() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(14)

            Divider()

            VStack(spacing: 10) {
                HStack {
                    Text("发件账号")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .leading)
                    Picker("", selection: Binding(
                        get: { composeVM.selectedAccountId },
                        set: { composeVM.selectAccount(id: $0) }
                    )) {
                        ForEach(composeVM.availableAccounts) { acc in
                            Text("\(acc.email) (\(acc.provider.displayName))").tag(acc.id)
                        }
                    }
                    .labelsHidden()
                }

                HStack {
                    Text("收件人")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .leading)
                    TextField("name@example.com", text: Binding(
                        get: { composeVM.toText },
                        set: { composeVM.updateDraft(to: $0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("抄送")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .leading)
                    TextField("可选，多个邮箱用逗号分隔", text: Binding(
                        get: { composeVM.ccText },
                        set: { composeVM.updateDraft(cc: $0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }

                HStack {
                    Text("主题")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(width: 60, alignment: .leading)
                    TextField("输入邮件主题…", text: Binding(
                        get: { composeVM.subject },
                        set: { composeVM.updateDraft(subject: $0) }
                    ))
                    .textFieldStyle(.roundedBorder)
                }

                TextEditor(text: Binding(
                    get: { composeVM.bodyText },
                    set: { composeVM.updateDraft(body: $0) }
                ))
                .font(.body)
                .frame(minHeight: 180)
                .padding(6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.12)))

                if !composeVM.attachments.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(composeVM.attachments.enumerated()), id: \.offset) { idx, att in
                                HStack(spacing: 5) {
                                    Image(systemName: "paperclip")
                                    Text(att.filename).font(.caption)
                                    Button {
                                        composeVM.removeAttachment(at: idx)
                                    } label: {
                                        Text("×")
                                            .padding(.horizontal, 2)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Color.secondary.opacity(0.14), in: Capsule())
                            }
                        }
                    }
                }

                if let err = composeVM.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(16)

            Divider()

            HStack {
                Button {
                    pickAttachment()
                } label: {
                    Label("添加附件", systemImage: "paperclip")
                }
                .buttonStyle(.bordered)

                Text(composeVM.lastDraftSavedAt != nil ? "草稿已自动保存" : "本地草稿保护")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Spacer()

                Button("保存草稿") {
                    Task { await composeVM.saveDraftNow() }
                }
                .buttonStyle(.bordered)

                Button("立即发送") {
                    let ks = keychainStore
                    let accountsSnapshot = composeVM.availableAccounts
                    composeVM.queueSend { accountId in
                        let acc = accountsSnapshot.first(where: { $0.id == accountId })
                        if acc?.authKind == .oauth2Pkce {
                            guard let tokens = try ks.loadOAuthTokens(accountId: accountId) else {
                                throw CoreClientError.rpcError(RpcError(code: .authError, message: "发件账号 OAuth2 授权凭据缺失，请重新授权", retryable: false))
                            }
                            return .oauth2(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt, scope: tokens.scope)
                        }
                        guard let pwd = try ks.loadPassword(accountId: accountId), !pwd.isEmpty else {
                            throw CoreClientError.rpcError(RpcError(code: .authError, message: "发件账号缺少钥匙串密码凭据，请重新接入", retryable: false))
                        }
                        return .password(username: acc?.email ?? accountId, secret: pwd)
                    }
                    if composeVM.errorMessage == nil {
                        composeVM.isPresented = false
                    }
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
            .background(.ultraThinMaterial)
        }
        .frame(width: 580)
    }

    private func pickAttachment() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        if panel.runModal() == .OK {
            for url in panel.urls {
                do {
                    let data = try Data(contentsOf: url)
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    composeVM.addAttachment(filename: url.lastPathComponent, contentType: mime, data: data)
                } catch {
                    composeVM.errorMessage = "读取附件「\(url.lastPathComponent)」失败：\(error.localizedDescription)"
                }
            }
        }
    }
}

// MARK: - Automation Rules Workspace

struct RulesWorkspaceView: View {
    @Bindable var rulesVM: RulesViewModel
    let onBackfillApplied: () async -> Void

    enum RuleActionKind: String, CaseIterable {
        case addLabel = "打标签"
        case markRead = "标为已读"
        case star = "加星标"
        case archive = "自动归档"
        case skipNotification = "静音免打扰"
        case markSpam = "移入垃圾邮件"
    }

    @State private var showCreateSheet = false
    @State private var editingRule: RuleDefinition?
    @State private var newRuleName = ""
    @State private var newMatchValue = ""
    @State private var newRuleField: RuleField = .subject
    @State private var newRuleOp: RuleOperator = .contains
    @State private var newActionKind: RuleActionKind = .addLabel
    @State private var newLabelName = "重点"
    @State private var formError: String?

    private var needsMatchValue: Bool {
        newRuleOp != .isTrue && newRuleOp != .isFalse
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("主动自动化与信息提取规则")
                            .font(.title3.weight(.semibold))
                        Text("Rust 引擎后台常驻收信，每封新邮件入库后 1ms 内自动触发以下流水线，全部在本地运行")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("+ 新建规则") {
                        resetRuleForm()
                        showCreateSheet = true
                    }
                    .buttonStyle(.bordered)

                    Button("对历史邮件补跑规则") {
                        Task {
                            await rulesVM.runAllEnabledBackfill()
                            await onBackfillApplied()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(rulesVM.rules.filter(\.enabled).isEmpty || rulesVM.isBackfilling)
                }

                if rulesVM.isBackfilling {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在补跑历史邮件：已扫描 \(rulesVM.backfillScannedCount) 封，命中 \(rulesVM.backfillMatchedCount) 封")
                            .font(.caption)
                    }
                    .padding(10)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    ForEach(rulesVM.rules) { rule in
                        RuleCardView(
                            rule: rule,
                            onToggle: { Task { await rulesVM.toggleRule(id: rule.id) } },
                            onEdit: {
                                populateRuleForm(from: rule)
                                showCreateSheet = true
                            },
                            onDelete: { Task { await rulesVM.deleteRule(id: rule.id) } },
                            onDryRun: { Task { await rulesVM.triggerBackfill(ruleId: rule.id, dryRun: true) } },
                            onApplyNow: {
                                Task {
                                    await rulesVM.triggerBackfill(ruleId: rule.id, dryRun: false)
                                    await onBackfillApplied()
                                }
                            }
                        )
                    }
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showCreateSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text(editingRule == nil ? "新建自动化规则" : "编辑自动化规则")
                    .font(.headline)
                TextField("规则名称", text: $newRuleName)
                    .textFieldStyle(.roundedBorder)

                Picker("匹配字段", selection: $newRuleField) {
                    Text("主题").tag(RuleField.subject)
                    Text("发件人").tag(RuleField.fromAddress)
                    Text("发件域名").tag(RuleField.fromDomain)
                    Text("收件人").tag(RuleField.toAddress)
                    Text("正文").tag(RuleField.bodyText)
                    Text("智能分类 (otp/bill/logistics)").tag(RuleField.category)
                    Text("包含附件").tag(RuleField.hasAttachment)
                }
                .onChange(of: newRuleField) { _, field in
                    if field == .hasAttachment && newRuleOp != .isTrue && newRuleOp != .isFalse {
                        newRuleOp = .isTrue
                    }
                }

                Picker("匹配方式", selection: $newRuleOp) {
                    Text("包含").tag(RuleOperator.contains)
                    Text("不包含").tag(RuleOperator.notContains)
                    Text("等于").tag(RuleOperator.equals)
                    Text("不等于").tag(RuleOperator.notEquals)
                    Text("开头为").tag(RuleOperator.startsWith)
                    Text("结尾为").tag(RuleOperator.endsWith)
                    Text("正则").tag(RuleOperator.matchesRegex)
                    Text("为真 (是)").tag(RuleOperator.isTrue)
                    Text("为假 (否)").tag(RuleOperator.isFalse)
                }

                if needsMatchValue {
                    TextField("匹配值（例如：发票、@github.com）", text: $newMatchValue)
                        .textFieldStyle(.roundedBorder)
                }

                Picker("执行动作", selection: $newActionKind) {
                    ForEach(RuleActionKind.allCases, id: \.self) { kind in
                        Text(kind.rawValue).tag(kind)
                    }
                }

                if newActionKind == .addLabel {
                    TextField("标签名", text: $newLabelName)
                        .textFieldStyle(.roundedBorder)
                }

                if let formError {
                    Text(formError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }

                HStack {
                    Spacer()
                    Button("取消") {
                        resetRuleForm()
                        showCreateSheet = false
                    }
                    Button("保存规则") {
                        let trimmedName = newRuleName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedVal = newMatchValue.trimmingCharacters(in: .whitespacesAndNewlines)
                        if needsMatchValue && trimmedVal.isEmpty {
                            formError = "请填写匹配值，或将匹配方式改为「为真 / 为假」"
                            return
                        }
                        if newRuleOp == .matchesRegex, (try? NSRegularExpression(pattern: trimmedVal)) == nil {
                            formError = "正则表达式语法无效"
                            return
                        }
                        let finalValue = needsMatchValue ? trimmedVal : (newRuleOp == .isTrue ? "true" : "false")
                        let condition = RuleConditionGroup(
                            op: .and,
                            predicates: [RulePredicate(field: newRuleField, operatorKind: newRuleOp, value: finalValue)]
                        )
                        let cleanLabel = newLabelName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let action: RuleAction = {
                            switch newActionKind {
                            case .addLabel: return .addLabel(label: cleanLabel.isEmpty ? "重点" : cleanLabel)
                            case .markRead: return .markRead
                            case .star: return .star
                            case .archive: return .moveToFolder(folderRole: .archive, folderName: "Archive")
                            case .skipNotification: return .skipNotification
                            case .markSpam: return .markSpam
                            }
                        }()
                        let finalName = trimmedName.isEmpty ? "自定义规则" : trimmedName
                        let targetEdit = editingRule
                        Task {
                            if var existing = targetEdit {
                                existing.name = finalName
                                existing.condition = condition
                                existing.actions = [action]
                                await rulesVM.updateRule(existing)
                            } else {
                                await rulesVM.createRule(
                                    name: finalName,
                                    condition: condition,
                                    actions: [action]
                                )
                            }
                            resetRuleForm()
                            showCreateSheet = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 460)
        }
    }

    private func resetRuleForm() {
        editingRule = nil
        newRuleName = ""
        newMatchValue = ""
        newRuleField = .subject
        newRuleOp = .contains
        newActionKind = .addLabel
        newLabelName = "重点"
        formError = nil
    }

    private func populateRuleForm(from rule: RuleDefinition) {
        editingRule = rule
        newRuleName = rule.name
        formError = nil
        if let first = rule.condition.predicates.first {
            newRuleField = first.field
            newRuleOp = first.operatorKind
            newMatchValue = first.value
        } else {
            newRuleField = .subject
            newRuleOp = .contains
            newMatchValue = ""
        }
        if let firstAction = rule.actions.first {
            switch firstAction {
            case let .addLabel(label):
                newActionKind = .addLabel
                newLabelName = label
            case .markRead:
                newActionKind = .markRead
            case .star:
                newActionKind = .star
            case .moveToFolder:
                newActionKind = .archive
            case .skipNotification:
                newActionKind = .skipNotification
            case .markSpam:
                newActionKind = .markSpam
            case .setCategory:
                newActionKind = .addLabel
            }
        }
    }
}

private struct RuleCardView: View {
    let rule: RuleDefinition
    let onToggle: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let onDryRun: () -> Void
    let onApplyNow: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(rule.name)
                        .font(.callout.weight(.semibold))
                    Text("优先级 #\(rule.priority) · \(rule.stopProcessing ? "命中后停止后续规则" : "继续执行后续规则")")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { rule.enabled },
                    set: { _ in onToggle() }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
            }

            Divider()

            HStack {
                Text("IF \(conditionSummary)")
                    .font(.caption2)
                    .lineLimit(1)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                Text("→ \(actionSummary)")
                    .font(.caption2.weight(.medium))
                    .lineLimit(1)
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))

                Spacer()

                Button("预演", action: onDryRun)
                    .buttonStyle(.borderless)
                    .font(.caption)
                Button("补跑", action: onApplyNow)
                    .buttonStyle(.borderless)
                    .font(.caption)
                Button("编辑", action: onEdit)
                    .buttonStyle(.borderless)
                    .font(.caption)
                Button("删除", role: .destructive, action: onDelete)
                    .buttonStyle(.borderless)
                    .font(.caption)
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.09)))
    }

    private var conditionSummary: String {
        let preds = rule.condition.predicates
        if !preds.isEmpty {
            let joiner = rule.condition.op == .and ? " 且 " : " 或 "
            return preds.map { pred in
                if pred.operatorKind == .isTrue { return "\(fieldLabel(pred.field))为真" }
                if pred.operatorKind == .isFalse { return "\(fieldLabel(pred.field))为假" }
                return pred.value.isEmpty ? fieldLabel(pred.field) : "\(fieldLabel(pred.field)):\(pred.value)"
            }.joined(separator: joiner)
        }
        return "\(rule.condition.op.rawValue.uppercased()) 组合条件"
    }

    private func fieldLabel(_ field: RuleField) -> String {
        switch field {
        case .subject: return "主题"
        case .fromAddress: return "发件人"
        case .fromDomain: return "域名"
        case .toAddress: return "收件人"
        case .bodyText: return "正文"
        case .hasAttachment: return "附件"
        case .category: return "分类"
        case let .header(name): return name
        case .accountId: return "账号"
        }
    }

    private var actionSummary: String {
        rule.actions.map { action in
            switch action {
            case .markRead: return "标为已读"
            case .star: return "星标"
            case let .addLabel(label): return "打标「\(label)」"
            case .moveToFolder: return "移动归档"
            case .setCategory: return "分类"
            case .skipNotification: return "静音"
            case .markSpam: return "垃圾邮件"
            }
        }.joined(separator: " + ")
    }
}
