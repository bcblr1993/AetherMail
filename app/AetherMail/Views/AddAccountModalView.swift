import AppKit
import SwiftUI

// MARK: - Add Account Modal (Clean Streamlined Onboarding)

struct AddAccountModalView: View {
    @Binding var isPresented: Bool
    let coreClient: any CoreClientProtocol
    let keychainStore: any KeychainStoreProtocol
    let avatarService: AccountAvatarService?
    let existingAccounts: [AccountConfig]
    let iCloudSync: ICloudConfigSyncService?
    let onRestoreFromICloud: ((String?) async -> String?)?
    let onAccountAdded: () async -> Void
    let onLoadDemoData: (() -> Void)?

    enum WizardStep: Equatable {
        case hub
        case connect(provider: ProviderKind, brandName: String)
        case connectedSuccess(email: String, provider: ProviderKind, brandName: String)
    }

    enum AuthMode: String, CaseIterable {
        case appPassword = "授权码 / 应用密码"
        case browserPkce = "浏览器 OAuth2"
        case manualToken = "手动 Token"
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
    @State private var restoreSecretInput = ""
    @State private var isRestoringICloud = false
    @State private var restoreErrorMessage: String?

    private let quickProviders: [(ProviderKind, String, String)] = [
        (.gmail, "Gmail", "应用密码 / OAuth2"),
        (.outlook, "Outlook / 365", "应用密码 / OAuth2"),
        (.qq, "QQ 邮箱", "16 位授权码"),
        (.netease163, "网易 163 / 126", "授权码直连"),
        (.icloud, "iCloud 邮箱", "App 专用密码"),
        (.customImap, "企业邮 / IMAP", "自定义服务器")
    ]

    init(
        isPresented: Binding<Bool>,
        coreClient: any CoreClientProtocol,
        keychainStore: any KeychainStoreProtocol,
        avatarService: AccountAvatarService? = nil,
        existingAccounts: [AccountConfig] = [],
        iCloudSync: ICloudConfigSyncService? = nil,
        onRestoreFromICloud: ((String?) async -> String?)? = nil,
        onAccountAdded: @escaping () async -> Void,
        onLoadDemoData: (() -> Void)? = nil
    ) {
        self._isPresented = isPresented
        self.coreClient = coreClient
        self.keychainStore = keychainStore
        self.avatarService = avatarService
        self.existingAccounts = existingAccounts
        self.iCloudSync = iCloudSync
        self.onRestoreFromICloud = onRestoreFromICloud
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
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("添加邮箱账号")
                        .font(.system(size: 16, weight: .semibold))
                    Text("凭据仅保存在本地 macOS 钥匙串中")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    cancelPendingConnect()
                    isPresented = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(AetherPalette.subtleSurface, in: Circle())
                }
                .buttonStyle(.plain)
            }

            if !allConnectedAccounts.isEmpty {
                connectedStrip
            }

            HairlineDivider()

            switch step {
            case .hub:
                hubView
            case let .connect(provider, brandName):
                connectView(provider: provider, brandName: brandName)
            case let .connectedSuccess(addedEmail, provider, brandName):
                successView(addedEmail: addedEmail, provider: provider, brandName: brandName)
            }
        }
        .padding(22)
        .frame(width: 540)
        .onAppear {
            refreshLocalDiscovery()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if case let .connect(provider, _) = step {
                checkClipboardForCode(provider: provider)
            }
        }
    }

    private var connectedStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(allConnectedAccounts) { acc in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(acc.provider.badgeColor)
                            .frame(width: 6, height: 6)
                        Text(acc.email)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(AetherPalette.subtleSurface, in: Capsule())
                }
            }
        }
    }

    // MARK: - Step 1: Hub

    private var hubView: some View {
        let liveDetection = EmailProviderDetector.isValidEmail(quickEmailInput)
            ? EmailProviderDetector.detect(email: quickEmailInput)
            : nil

        return VStack(alignment: .leading, spacing: 16) {
            if let sync = iCloudSync, let summary = sync.remoteVaultSummary, let onRestoreFromICloud {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "icloud.and.arrow.down.fill")
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("检测到 iCloud 加密配置备份")
                                .font(.callout.weight(.semibold))
                            Text("来自 \(summary.deviceName) · \(summary.accountCount) 个账号、\(summary.ruleCount) 条规则（\(summary.updatedAt.formatted(date: .abbreviated, time: .shortened))）")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if sync.canAutoDecrypt {
                            Button(isRestoringICloud ? "恢复中…" : "一键自动恢复") {
                                isRestoringICloud = true
                                restoreErrorMessage = nil
                                Task {
                                    let err = await onRestoreFromICloud(nil)
                                    isRestoringICloud = false
                                    if let err {
                                        restoreErrorMessage = err
                                    } else {
                                        isPresented = false
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isRestoringICloud)
                        }
                    }

                    if !sync.canAutoDecrypt {
                        HStack(spacing: 8) {
                            SecureField("输入同步口令或恢复密钥 (AMVK-…)", text: $restoreSecretInput)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button(isRestoringICloud ? "解密中…" : "解密恢复") {
                                isRestoringICloud = true
                                restoreErrorMessage = nil
                                let secret = restoreSecretInput
                                Task {
                                    let err = await onRestoreFromICloud(secret)
                                    isRestoringICloud = false
                                    if let err {
                                        restoreErrorMessage = err
                                    } else {
                                        isPresented = false
                                    }
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(isRestoringICloud || restoreSecretInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }

                    if let err = restoreErrorMessage {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(12)
                .background(AetherPalette.activeSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                        .stroke(AetherPalette.activeBorder, lineWidth: 0.75)
                )
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "envelope")
                        .foregroundStyle(.secondary)
                    TextField("输入邮箱地址，自动匹配服务器…", text: $quickEmailInput)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .onSubmit {
                            if EmailProviderDetector.isValidEmail(quickEmailInput) {
                                enterConnectFlow(withEmail: quickEmailInput)
                            }
                        }
                    Button("继续") {
                        enterConnectFlow(withEmail: quickEmailInput)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!EmailProviderDetector.isValidEmail(quickEmailInput))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                        .stroke(liveDetection != nil ? AetherPalette.activeBorder : AetherPalette.hairline, lineWidth: 1)
                )

                if let detection = liveDetection {
                    Text("已识别：\(detection.brandName)")
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
                }
            }

            if !discoveredAccounts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("本机发现的邮箱")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(discoveredAccounts) { item in
                                Button {
                                    enterConnectFlow(withEmail: item.email)
                                } label: {
                                    HStack(spacing: 7) {
                                        Circle()
                                            .fill(item.provider.badgeColor)
                                            .frame(width: 7, height: 7)
                                        Text(item.email)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.primary)
                                        if item.alreadyConnected || allConnectedAccounts.contains(where: { $0.email.caseInsensitiveCompare(item.email) == .orderedSame }) {
                                            Image(systemName: "checkmark")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(AetherPalette.subtleSurface, in: Capsule())
                                    .overlay(Capsule().stroke(AetherPalette.hairline, lineWidth: 0.5))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("选择服务商")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                    ForEach(quickProviders, id: \.0) { item in
                        Button {
                            enterConnectFlow(provider: item.0, brandName: item.1)
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Circle().fill(item.0.badgeColor).frame(width: 7, height: 7)
                                    Text(item.1)
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                }
                                Text(item.2)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                                    .stroke(AetherPalette.hairline, lineWidth: 0.5)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HairlineDivider()

            HStack {
                if allConnectedAccounts.isEmpty, let onLoadDemoData {
                    Button("浏览示例数据") { onLoadDemoData() }
                        .buttonStyle(.bordered)
                }
                Spacer()
                Button(allConnectedAccounts.isEmpty ? "取消" : "完成") {
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    // MARK: - Step 2: Connect

    private func connectView(provider: ProviderKind, brandName: String) -> some View {
        let guide = ProviderSetupGuide.guide(for: provider, brandName: brandName)

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button("← 返回") {
                    cancelPendingConnect()
                    step = .hub
                    clearErrors()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                Spacer()
                HStack(spacing: 6) {
                    Circle().fill(provider.badgeColor).frame(width: 7, height: 7)
                    Text(brandName)
                        .font(.callout.weight(.semibold))
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                TextField("邮箱地址", text: $email)
                    .textFieldStyle(.roundedBorder)
                TextField("显示名称（可选）", text: $displayName)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(guide.title)
                        .font(.caption.weight(.medium))
                    Spacer()
                    if let url = guide.helpURL {
                        Button(guide.helpButtonTitle) {
                            NSWorkspace.shared.open(url)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .foregroundStyle(Color.accentColor)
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
            .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))

            if authMode == .appPassword {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        SecureField(guide.passwordPlaceholder, text: $secret)
                            .textFieldStyle(.roundedBorder)
                        Button("粘贴") {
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
                            Text("填入剪贴板中的授权码")
                                .font(.caption)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            } else if authMode == .browserPkce {
                TextField("OAuth2 Client ID", text: $oauthClientId)
                    .textFieldStyle(.roundedBorder)
            } else {
                SecureField("OAuth2 Access Token", text: $secret)
                    .textFieldStyle(.roundedBorder)
            }

            DisclosureGroup("高级设置（OAuth2 / 自定义 IMAP）", isExpanded: $showAdvanced) {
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
                        TextField("IMAP 主机", text: $imapHost).textFieldStyle(.roundedBorder)
                        TextField("端口", text: $imapPort).textFieldStyle(.roundedBorder).frame(width: 64)
                        Picker("", selection: $imapTls) {
                            Text("SSL").tag(TlsMode.implicitTls)
                            Text("STARTTLS").tag(TlsMode.startTls)
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                    HStack {
                        TextField("SMTP 主机", text: $smtpHost).textFieldStyle(.roundedBorder)
                        TextField("端口", text: $smtpPort).textFieldStyle(.roundedBorder).frame(width: 64)
                        Picker("", selection: $smtpTls) {
                            Text("SSL").tag(TlsMode.implicitTls)
                            Text("STARTTLS").tag(TlsMode.startTls)
                        }
                        .labelsHidden()
                        .frame(width: 92)
                    }
                }
                .padding(.top, 6)
            }
            .font(.caption)
            .foregroundStyle(.secondary)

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
                .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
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
                    Button("取消") { cancelPendingConnect() }
                        .buttonStyle(.bordered)
                }
                Button(authMode == .browserPkce ? "浏览器授权" : "验证并添加") {
                    connectTask?.cancel()
                    connectTask = Task { await saveAndSyncAccount(provider: provider, brandName: brandName) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSubmitting || !canSubmit(provider: provider))
            }
        }
    }

    // MARK: - Step 3: Success

    private func successView(addedEmail: String, provider: ProviderKind, brandName: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(.green)

            VStack(spacing: 4) {
                Text("\(addedEmail) 已添加")
                    .font(.headline)
                Text("\(brandName) · 正在后台同步邮件")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 10) {
                Button("继续添加") {
                    quickEmailInput = ""
                    clearErrors()
                    refreshLocalDiscovery()
                    step = .hub
                }
                .buttonStyle(.bordered)

                Button("完成") {
                    isPresented = false
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    // MARK: - Helpers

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
            errorSummary = "该邮箱（\(resolvedEmail)）已存在"
            errorHint = "可在左侧边栏右键该邮箱进行同步或重命名。"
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
                    return
                }
                clientIdStore.saveClientId(cid, for: provider)
                progressStage = "等待浏览器授权…"

                let server = try await OAuthLoopbackServer()
                activeOAuthServer = server
                defer {
                    if activeOAuthServer === server { activeOAuthServer = nil }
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
                    errorSummary = "OAuth2 状态校验失败"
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
                    if resolvedEmail.isEmpty { resolvedEmail = profile.email }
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
                    errorSummary = "未能读取邮箱地址，请手动填写"
                    return
                }
                if allConnectedAccounts.contains(where: { $0.email.caseInsensitiveCompare(resolvedEmail) == .orderedSame }) {
                    if savedCustomAvatar { avatarService?.removeAvatarCache(forAccountId: accountId) }
                    errorSummary = "该邮箱（\(resolvedEmail)）已存在"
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

            progressStage = "正在验证并拉取邮件…"
            let saved = try await coreClient.upsertAccount(config)
            do {
                try await coreClient.syncAccount(accountId: accountId, credentials: credentials, fullSync: true)
            } catch {
                try? await coreClient.deleteAccount(accountId: accountId)
                try? keychainStore.deleteCredential(accountId: accountId)
                avatarService?.removeAvatarCache(forAccountId: accountId)
                throw error
            }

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
