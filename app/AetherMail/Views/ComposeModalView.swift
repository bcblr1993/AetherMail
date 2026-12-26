import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Clean Compose Modal

struct ComposeModalView: View {
    @Bindable var composeVM: ComposeViewModel
    let keychainStore: any KeychainStoreProtocol

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("新邮件")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button {
                    composeVM.closeAndPreserveDraftIfNeeded()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(AetherPalette.subtleSurface, in: Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            HairlineDivider()

            VStack(spacing: 0) {
                composeFieldRow(label: "发件人") {
                    Picker("", selection: Binding(
                        get: { composeVM.selectedAccountId },
                        set: { composeVM.selectAccount(id: $0) }
                    )) {
                        ForEach(composeVM.availableAccounts) { acc in
                            Text("\(acc.displayName ?? acc.provider.displayName) <\(acc.email)>").tag(acc.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                }
                HairlineDivider(insetLeading: 18, insetTrailing: 18)

                composeFieldRow(label: "收件人") {
                    TextField("name@example.com", text: Binding(
                        get: { composeVM.toText },
                        set: { composeVM.updateDraft(to: $0) }
                    ))
                    .textFieldStyle(.plain)
                }
                HairlineDivider(insetLeading: 18, insetTrailing: 18)

                composeFieldRow(label: "抄送") {
                    HStack {
                        TextField("可选，逗号分隔", text: Binding(
                            get: { composeVM.ccText },
                            set: { composeVM.updateDraft(cc: $0) }
                        ))
                        .textFieldStyle(.plain)
                        if !composeVM.showBccField {
                            Button("密送") {
                                composeVM.showBccField = true
                            }
                            .buttonStyle(.plain)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                HairlineDivider(insetLeading: 18, insetTrailing: 18)

                if composeVM.showBccField {
                    composeFieldRow(label: "密送") {
                        TextField("可选，逗号分隔", text: Binding(
                            get: { composeVM.bccText },
                            set: { composeVM.updateDraft(bcc: $0) }
                        ))
                        .textFieldStyle(.plain)
                    }
                    HairlineDivider(insetLeading: 18, insetTrailing: 18)
                }

                composeFieldRow(label: "主题") {
                    TextField("输入主题…", text: Binding(
                        get: { composeVM.subject },
                        set: { composeVM.updateDraft(subject: $0) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.callout.weight(.medium))
                }
                HairlineDivider()

                TextEditor(text: Binding(
                    get: { composeVM.bodyText },
                    set: { composeVM.updateDraft(body: $0) }
                ))
                .font(.body)
                .scrollContentBackground(.hidden)
                .frame(minHeight: 220)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                if !composeVM.attachments.isEmpty {
                    HairlineDivider()
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(composeVM.attachments.enumerated()), id: \.offset) { idx, att in
                                HStack(spacing: 5) {
                                    Image(systemName: "paperclip")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                    Text(att.filename).font(.caption)
                                    Button {
                                        composeVM.removeAttachment(at: idx)
                                    } label: {
                                        Image(systemName: "xmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(.secondary)
                                            .padding(2)
                                            .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(AetherPalette.subtleSurface, in: Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
                }

                if let err = composeVM.errorMessage {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 18)
                        .padding(.bottom, 8)
                }
            }

            HairlineDivider()

            HStack(spacing: 10) {
                Button {
                    pickAttachment()
                } label: {
                    Image(systemName: "paperclip")
                        .font(.callout)
                }
                .buttonStyle(.borderless)
                .help("添加附件")

                Menu {
                    ForEach(ReadingAndComposePreferences.defaultSnippets, id: \.title) { snippet in
                        Button(snippet.title) {
                            composeVM.insertSnippet(snippet.body)
                        }
                    }
                } label: {
                    Image(systemName: "text.insert")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("插入常用回复模板")

                if composeVM.lastDraftSavedAt != nil {
                    Text("草稿已保存")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Button("存草稿") {
                    Task { await composeVM.saveDraftNow() }
                }
                .buttonStyle(.bordered)

                Button("发送") {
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
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 580)
    }

    private func composeFieldRow<Content: View>(label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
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
