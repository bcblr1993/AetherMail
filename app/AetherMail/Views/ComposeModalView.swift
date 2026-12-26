import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Clean Compose Modal

struct ComposeModalView: View {
    @Bindable var composeVM: ComposeViewModel
    let keychainStore: any KeychainStoreProtocol
    var onScheduleSend: ((ComposeMessage, Date) -> Void)? = nil
    @State private var isDropTargeted = false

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
                    ForEach(ReadingAndComposePreferences.shared.customTemplates) { tpl in
                        Button(tpl.title) {
                            composeVM.insertSnippet(tpl.body)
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

                if let onScheduleSend {
                    Menu {
                        ForEach(SnoozePreset.allCases, id: \.self) { preset in
                            Button(preset.title) {
                                if let msg = composeVM.buildValidatedComposeMessage() {
                                    onScheduleSend(msg, preset.targetDate())
                                    Task { await composeVM.clearAfterScheduling() }
                                }
                            }
                        }
                    } label: {
                        Label("定时发", systemImage: "clock")
                            .font(.callout)
                    }
                    .menuStyle(.borderedButton)
                    .fixedSize()
                    .help("定时发送邮件")
                }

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
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous))
                    .overlay {
                        Label("松开鼠标添加附件", systemImage: "paperclip.circle.fill")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFileProviders(providers)
        }
    }

    private func handleDroppedFileProviders(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            accepted = true
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                let url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let direct = item as? URL {
                    url = direct
                } else if let nsurl = item as? NSURL {
                    url = nsurl as URL
                } else {
                    url = nil
                }
                guard let fileURL = url, fileURL.isFileURL else { return }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: fileURL.path, isDirectory: &isDir), !isDir.boolValue,
                      let data = try? Data(contentsOf: fileURL) else {
                    return
                }
                let mime = UTType(filenameExtension: fileURL.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                let filename = fileURL.lastPathComponent
                Task { @MainActor in
                    composeVM.addAttachment(filename: filename, contentType: mime, data: data)
                }
            }
        }
        return accepted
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
