import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Cmd+K Instant Search Modal

struct SearchModalView: View {
    @Bindable var searchVM: SearchViewModel
    let accounts: [AccountConfig]
    let onSelectMessage: (String) async -> Void

    @FocusState private var isInputFocused: Bool

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { searchVM.close() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(Color.accentColor)
                    TextField("搜索主题、正文、发件人、单号、发票…（支持 from: / has:attachment）", text: Binding(
                        get: { searchVM.query },
                        set: { searchVM.updateQuery($0) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.body)
                    .focused($isInputFocused)
                    .onSubmit {
                        Task { await searchVM.executeSearchNow() }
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

                if searchVM.results.isEmpty {
                    VStack(spacing: 8) {
                        Text(searchVM.query.isEmpty ? "输入关键词开始极速全文检索" : "未找到匹配「\(searchVM.query)」的邮件")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 180)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(searchVM.results) { hit in
                                Button {
                                    Task {
                                        await searchVM.selectResult(hit, onJump: onSelectMessage)
                                    }
                                } label: {
                                    SearchHitRow(
                                        hit: hit,
                                        providerColor: accounts.first(where: { $0.id == hit.message.accountId })?.provider.badgeColor ?? .gray
                                    )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 340)
                }

                Divider()

                HStack {
                    Text("Tantivy + jieba-rs 中文分词引擎 · 命中 \(searchVM.totalHits) 封")
                    Spacer()
                    Text("点击任意结果立即跳转")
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
        .onAppear {
            isInputFocused = true
            Task { await searchVM.executeSearchNow() }
        }
    }
}

private struct SearchHitRow: View {
    let hit: SearchHit
    let providerColor: Color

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
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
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

// MARK: - Add Account Modal

struct AddAccountModalView: View {
    @Binding var isPresented: Bool
    let coreClient: any CoreClientProtocol
    let keychainStore: any KeychainStoreProtocol
    let onAccountAdded: () async -> Void

    @State private var selectedProvider: ProviderKind?
    @State private var email = ""
    @State private var displayName = ""
    @State private var secret = ""
    @State private var imapHost = ""
    @State private var imapPort = "993"
    @State private var smtpHost = ""
    @State private var smtpPort = "465"
    @State private var statusMessage: String?

    private let providers: [(ProviderKind, String, String)] = [
        (.gmail, "Gmail", "OAuth2 + Gmail REST API"),
        (.outlook, "Outlook / 365", "OAuth2 + MS Graph API"),
        (.qq, "QQ 邮箱", "IMAP IDLE + GB18030 修复"),
        (.netease163, "网易 163 / 126", "IMAP ID 扩展自动兼容"),
        (.icloud, "iCloud 邮箱", "IMAP + SMTP 自动配置"),
        (.customImap, "企业邮 / 通用 IMAP", "自定义 SSL/STARTTLS")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("添加邮箱账号")
                        .font(.headline)
                    Text("所有凭据均加密存放在 macOS Keychain，邮件 100% 本地直连同步")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("✕") { isPresented = false }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }

            if let provider = selectedProvider {
                providerConfigForm(provider: provider)
            } else {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    ForEach(providers, id: \.0) { item in
                        Button {
                            selectedProvider = item.0
                            displayName = item.1
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Circle().fill(item.0.badgeColor).frame(width: 9, height: 9)
                                    Text(item.1).font(.callout.weight(.semibold))
                                    Spacer()
                                }
                                Text(item.2)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.10)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            if let statusMessage {
                Text(statusMessage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
        .padding(20)
        .frame(width: 520)
    }

    private func providerConfigForm(provider: ProviderKind) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("← 返回选择") { selectedProvider = nil }
                    .buttonStyle(.borderless)
                Spacer()
                Text(provider.displayName)
                    .font(.callout.weight(.semibold))
            }

            TextField("邮箱地址（例如 name@example.com）", text: $email)
                .textFieldStyle(.roundedBorder)
            TextField("显示名称", text: $displayName)
                .textFieldStyle(.roundedBorder)

            if provider == .gmail || provider == .outlook {
                SecureField("OAuth2 Access Token / Client ID（或授权码）", text: $secret)
                    .textFieldStyle(.roundedBorder)
            } else {
                SecureField("应用专用密码 / IMAP 授权码", text: $secret)
                    .textFieldStyle(.roundedBorder)
            }

            if provider == .customImap {
                HStack {
                    TextField("IMAP 服务器", text: $imapHost).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $imapPort).textFieldStyle(.roundedBorder).frame(width: 72)
                }
                HStack {
                    TextField("SMTP 服务器", text: $smtpHost).textFieldStyle(.roundedBorder)
                    TextField("端口", text: $smtpPort).textFieldStyle(.roundedBorder).frame(width: 72)
                }
            }

            HStack {
                Spacer()
                Button("保存并接入") {
                    Task { await saveAccount(provider: provider) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(email.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func saveAccount(provider: ProviderKind) async {
        let trimmedEmail = email.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "acc-\(provider.rawValue)-\(UUID().uuidString.prefix(8))"
        let auth: AuthKind = (provider == .gmail || provider == .outlook) ? .oauth2Pkce : .appPassword
        let imapEndpoint: ServerEndpoint? = provider == .customImap && !imapHost.isEmpty
            ? ServerEndpoint(host: imapHost, port: UInt16(imapPort) ?? 993, tls: .implicitTls)
            : nil
        let smtpEndpoint: ServerEndpoint? = provider == .customImap && !smtpHost.isEmpty
            ? ServerEndpoint(host: smtpHost, port: UInt16(smtpPort) ?? 465, tls: .implicitTls)
            : nil

        let config = AccountConfig(
            id: id,
            email: trimmedEmail,
            displayName: displayName.isEmpty ? provider.displayName : displayName,
            provider: provider,
            authKind: auth,
            imap: imapEndpoint,
            smtp: smtpEndpoint
        )

        do {
            if !secret.isEmpty {
                if auth == .oauth2Pkce {
                    try keychainStore.saveOAuthTokens(OAuthTokens(accessToken: secret), accountId: id)
                } else {
                    try keychainStore.savePassword(secret, accountId: id)
                }
            }
            _ = try await coreClient.upsertAccount(config)
            await onAccountAdded()
            isPresented = false
        } catch {
            statusMessage = "保存失败：\(error.localizedDescription)"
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
                Button("✕") { composeVM.isPresented = false }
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
                                    Button("×") {
                                        composeVM.removeAttachment(at: idx)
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
                    composeVM.queueSend { accountId in
                        if let tokens = try? ks.loadOAuthTokens(accountId: accountId) {
                            return .oauth2(accessToken: tokens.accessToken, refreshToken: tokens.refreshToken, expiresAt: tokens.expiresAt, scope: tokens.scope)
                        }
                        let pwd = (try? ks.loadPassword(accountId: accountId)) ?? ""
                        return .password(username: accountId, secret: pwd)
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
                if let data = try? Data(contentsOf: url) {
                    let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    composeVM.addAttachment(filename: url.lastPathComponent, contentType: mime, data: data)
                }
            }
        }
    }
}

// MARK: - Automation Rules Workspace

struct RulesWorkspaceView: View {
    @Bindable var rulesVM: RulesViewModel
    @State private var showCreateSheet = false
    @State private var newRuleName = ""
    @State private var newMatchValue = ""
    @State private var newRuleField: RuleField = .subject
    @State private var newLabelName = "重点"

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
                    Button("+ 新建规则") { showCreateSheet = true }
                        .buttonStyle(.bordered)

                    Button("对历史邮件补跑规则") {
                        if let first = rulesVM.rules.first {
                            Task { await rulesVM.triggerBackfill(ruleId: first.id, dryRun: false) }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(rulesVM.rules.isEmpty || rulesVM.isBackfilling)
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
                            onDelete: { Task { await rulesVM.deleteRule(id: rule.id) } },
                            onBackfill: { Task { await rulesVM.triggerBackfill(ruleId: rule.id, dryRun: true) } }
                        )
                    }
                }
            }
            .padding(24)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showCreateSheet) {
            VStack(alignment: .leading, spacing: 12) {
                Text("新建自动化规则")
                    .font(.headline)
                TextField("规则名称", text: $newRuleName)
                    .textFieldStyle(.roundedBorder)
                TextField("匹配关键词（主题包含）", text: $newMatchValue)
                    .textFieldStyle(.roundedBorder)
                TextField("添加标签", text: $newLabelName)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { showCreateSheet = false }
                    Button("保存规则") {
                        let condition = RuleConditionGroup(
                            op: .and,
                            predicates: [RulePredicate(field: newRuleField, operatorKind: .contains, value: newMatchValue)]
                        )
                        Task {
                            await rulesVM.createRule(
                                name: newRuleName.isEmpty ? "自定义规则" : newRuleName,
                                condition: condition,
                                actions: [.addLabel(label: newLabelName)]
                            )
                            newRuleName = ""
                            newMatchValue = ""
                            showCreateSheet = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(20)
            .frame(width: 400)
        }
    }
}

private struct RuleCardView: View {
    let rule: RuleDefinition
    let onToggle: () -> Void
    let onDelete: () -> Void
    let onBackfill: () -> Void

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
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                Text("→ \(actionSummary)")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 6))

                Spacer()

                Button("预演", action: onBackfill)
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
        if let first = rule.condition.predicates.first {
            return "\(first.value)"
        }
        return "\(rule.condition.op.rawValue.uppercased()) 组合条件"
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
