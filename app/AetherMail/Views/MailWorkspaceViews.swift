import AppKit
import SwiftUI

// MARK: - Provider & Avatar Styling Helpers

extension ProviderKind {
    var badgeColor: Color {
        switch self {
        case .gmail: return Color(red: 0.918, green: 0.263, blue: 0.208)
        case .qq: return Color(red: 0.961, green: 0.620, blue: 0.043)
        case .outlook: return Color(red: 0.000, green: 0.471, blue: 0.831)
        case .netease163: return Color(red: 0.851, green: 0.188, blue: 0.145)
        case .icloud: return Color(red: 0.231, green: 0.510, blue: 0.965)
        case .customImap: return Color(red: 0.545, green: 0.361, blue: 0.965)
        }
    }

    var protocolTag: String {
        switch self {
        case .gmail: return "API"
        case .qq: return "IDLE"
        case .outlook: return "Graph"
        case .netease163: return "IMAP ID"
        case .icloud: return "IMAP"
        case .customImap: return "IMAP"
        }
    }
}

private func avatarVisuals(for from: EmailAddress) -> (initials: String, color: Color) {
    let source = (from.name?.isEmpty == false ? from.name! : from.address)
    let lower = source.lowercased()
    if lower.contains("github") { return ("GH", Color(red: 0.14, green: 0.16, blue: 0.18)) }
    if lower.contains("招商") { return ("招", Color(red: 0.78, green: 0.09, blue: 0.11)) }
    if lower.contains("顺丰") { return ("顺", Color(red: 0.10, green: 0.10, blue: 0.11)) }
    if lower.contains("apple store") || lower.contains("发票") { return ("票", Color(red: 0.15, green: 0.39, blue: 0.92)) }
    if lower.contains("apple") { return ("", Color(red: 0.07, green: 0.09, blue: 0.15)) }
    if lower.contains("microsoft") { return ("MS", Color(red: 0.00, green: 0.47, blue: 0.83)) }
    if lower.contains("腾讯") { return ("云", Color(red: 0.00, green: 0.32, blue: 0.85)) }

    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    let first = trimmed.first.map { String($0).uppercased() } ?? "A"
    return (first, Color.accentColor)
}

private func relativeTimestamp(_ date: Date) -> String {
    let delta = Date().timeIntervalSince(date)
    if delta < 180 { return "刚刚" }
    let cal = Calendar.current
    if cal.isDateInToday(date) {
        return date.formatted(date: .omitted, time: .shortened)
    }
    if cal.isDateInYesterday(date) {
        return "昨天"
    }
    return date.formatted(.dateTime.month().day())
}

// MARK: - Pane 1: Sidebar

struct SidebarRowFramesPreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

private extension View {
    func reportSidebarRowFrame(_ rowId: String) -> some View {
        background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: SidebarRowFramesPreferenceKey.self,
                    value: [rowId: proxy.frame(in: .named("sidebar-pane"))]
                )
            }
            .allowsHitTesting(false)
        }
    }
}

private struct SidebarRowButtonStyle: ButtonStyle {
    var isActive: Bool
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        SidebarRowButtonBody(
            configuration: configuration,
            isActive: isActive,
            cornerRadius: cornerRadius
        )
    }
}

private struct SidebarRowButtonBody: View {
    let configuration: ButtonStyle.Configuration
    let isActive: Bool
    let cornerRadius: CGFloat
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fillColor, in: RoundedRectangle(cornerRadius: cornerRadius))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius))
            .onHover { isHovered = $0 }
    }

    private var fillColor: Color {
        if isActive {
            return configuration.isPressed
                ? Color.accentColor.opacity(0.22)
                : Color.accentColor.opacity(0.15)
        }
        if configuration.isPressed {
            return Color.primary.opacity(0.10)
        }
        if isHovered {
            return Color.primary.opacity(0.06)
        }
        return .clear
    }
}

struct SidebarPaneView: View {
    let inboxVM: InboxViewModel
    let rulesVM: RulesViewModel
    let avatarService: AccountAvatarService
    let onOpenAddAccount: () -> Void
    let onSyncAccount: (AccountConfig) -> Void
    let onRenameAccount: (AccountConfig, String) -> Void
    let onDeleteAccount: (AccountConfig) -> Void
    var onToggleBackfillPause: () -> Void = {}
    var onTriggerBackfill: () -> Void = {}

    @State private var accountPendingRename: AccountConfig?
    @State private var renameDraft = ""
    @State private var accountPendingDelete: AccountConfig?

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    sidebarSection(title: "收件箱") {
                        sidebarRow(
                            view: .unified,
                            title: "统一收件箱",
                            icon: "tray.fill",
                            iconColor: .accentColor,
                            badge: "\(inboxVM.unifiedCount)",
                            pillBadge: true
                        )
                        sidebarRow(
                            view: .starred,
                            title: "星标重要",
                            icon: "star.fill",
                            iconColor: .orange,
                            badge: "\(inboxVM.starredCount)"
                        )
                        sidebarRow(
                            view: .sent,
                            title: "已发送",
                            icon: "paperplane.fill",
                            iconColor: .blue,
                            badge: "\(inboxVM.sentCount)"
                        )
                        sidebarRow(
                            view: .archive,
                            title: "已归档",
                            icon: "archivebox.fill",
                            iconColor: .secondary,
                            badge: "\(inboxVM.archiveCount)"
                        )
                        sidebarRow(
                            view: .trash,
                            title: "废纸篓",
                            icon: "trash.fill",
                            iconColor: .red,
                            badge: "\(inboxVM.trashCount)"
                        )
                    }

                    sidebarSection(title: "智能提取中心", trailing: "自动") {
                        sidebarRow(
                            view: .otp,
                            title: "验证码助手",
                            icon: "lock.shield.fill",
                            iconColor: .blue,
                            badge: "\(inboxVM.otpCount)",
                            pillBadge: true
                        )
                        sidebarRow(
                            view: .bill,
                            title: "账单与发票",
                            icon: "doc.text.fill",
                            iconColor: .orange,
                            badge: inboxVM.totalBillsFormatted
                        )
                        sidebarRow(
                            view: .logistics,
                            title: "物流追踪",
                            icon: "shippingbox.fill",
                            iconColor: .green,
                            badge: "\(inboxVM.inTransitLogisticsCount) 在途"
                        )
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("已连接邮箱")
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button("+ 添加", action: onOpenAddAccount)
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 2)

                        if inboxVM.accounts.isEmpty {
                            Text("暂无已连接邮箱")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                        } else {
                            ForEach(inboxVM.accounts) { account in
                                accountRow(account)
                            }
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            VStack(spacing: 10) {
                Button {
                    Task { await inboxVM.selectView(.rules) }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "bolt.fill")
                            .foregroundStyle(Color.accentColor)
                        Text("自动化规则引擎")
                            .font(.callout)
                            .fontWeight(.medium)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(rulesVM.enabledRulesCount) 启用")
                            .font(.caption.monospacedDigit())
                            .lineLimit(1)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 5))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(SidebarRowButtonStyle(isActive: inboxVM.selectedView == .rules))
                .contentShape(RoundedRectangle(cornerRadius: 8))
                .reportSidebarRowFrame("sidebar-row-rules")
                .accessibilityIdentifier("sidebar-row-rules")

                if inboxVM.isBackfillingHistory || inboxVM.isBackfillPaused {
                    HStack(spacing: 6) {
                        if inboxVM.isBackfillingHistory {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "pause.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(inboxVM.isBackfillPaused ? "历史回填已暂停 (\(inboxVM.backfillFetchedTotal))" : "正在回填历史邮件 (\(inboxVM.backfillFetchedTotal))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer()
                        Button(inboxVM.isBackfillPaused ? "继续" : "暂停", action: onToggleBackfillPause)
                            .buttonStyle(.borderless)
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
                } else if !inboxVM.accounts.isEmpty {
                    HStack {
                        Text("历史同步")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("拉取更早邮件", action: onTriggerBackfill)
                            .buttonStyle(.borderless)
                            .font(.caption2)
                            .foregroundStyle(Color.accentColor)
                    }
                    .padding(.horizontal, 10)
                }

                StorageHealthCardView(stats: inboxVM.storageStats)
            }
            .padding(10)
        }
        .coordinateSpace(name: "sidebar-pane")
        .background(.ultraThinMaterial)
        .alert("重命名邮箱显示名称", isPresented: Binding(
            get: { accountPendingRename != nil },
            set: { if !$0 { accountPendingRename = nil } }
        )) {
            TextField("例如：工作 Gmail、主力 QQ", text: $renameDraft)
            Button("取消", role: .cancel) { accountPendingRename = nil }
            Button("保存") {
                if let target = accountPendingRename {
                    onRenameAccount(target, renameDraft)
                }
                accountPendingRename = nil
            }
        } message: {
            if let target = accountPendingRename {
                Text("为 \(target.email) 设置更易辨识的名称")
            }
        }
        .alert("确认移除此邮箱账号？", isPresented: Binding(
            get: { accountPendingDelete != nil },
            set: { if !$0 { accountPendingDelete = nil } }
        )) {
            Button("取消", role: .cancel) { accountPendingDelete = nil }
            Button("移除", role: .destructive) {
                if let target = accountPendingDelete {
                    onDeleteAccount(target)
                }
                accountPendingDelete = nil
            }
        } message: {
            if let target = accountPendingDelete {
                Text("将从本地移除 \(target.email) 及其本地缓存邮件和钥匙串凭据（不会删除云端服务器上的邮件）。")
            }
        }
    }

    @ViewBuilder
    private func sidebarSection<Content: View>(
        title: String,
        trailing: String? = nil,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.caption)
                    .fontWeight(.medium)
                    .foregroundStyle(.secondary)
                Spacer()
                if let trailing {
                    Text(trailing)
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 2)
            content()
        }
    }

    private func sidebarAccessibilityId(for view: SidebarView) -> String {
        switch view {
        case .unified: return "sidebar-row-unified"
        case .starred: return "sidebar-row-starred"
        case .sent: return "sidebar-row-sent"
        case .archive: return "sidebar-row-archive"
        case .trash: return "sidebar-row-trash"
        case .otp: return "sidebar-row-otp"
        case .bill: return "sidebar-row-bill"
        case .logistics: return "sidebar-row-logistics"
        case let .account(id): return "sidebar-row-account-\(id)"
        case .rules: return "sidebar-row-rules"
        }
    }

    private func sidebarRow(
        view: SidebarView,
        title: String,
        icon: String,
        iconColor: Color,
        badge: String,
        pillBadge: Bool = false
    ) -> some View {
        let isActive = inboxVM.selectedView == view
        return Button {
            Task { await inboxVM.selectView(view) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isActive ? Color.accentColor : iconColor)
                    .frame(width: 18)
                Text(title)
                    .font(.callout)
                    .fontWeight(isActive ? .semibold : .regular)
                    .foregroundStyle(isActive ? Color.accentColor : .primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(badge)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(pillBadge ? .primary : .secondary)
                    .lineLimit(1)
                    .padding(.horizontal, pillBadge ? 6 : 0)
                    .padding(.vertical, pillBadge ? 2 : 0)
                    .background(
                        pillBadge ? AnyShapeStyle(.background) : AnyShapeStyle(.clear),
                        in: RoundedRectangle(cornerRadius: 5)
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(SidebarRowButtonStyle(isActive: isActive))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .reportSidebarRowFrame(sidebarAccessibilityId(for: view))
        .accessibilityIdentifier(sidebarAccessibilityId(for: view))
    }

    private func accountRow(_ account: AccountConfig) -> some View {
        let view = SidebarView.account(account.id)
        let isActive = inboxVM.selectedView == view
        return Button {
            Task { await inboxVM.selectView(view) }
        } label: {
            HStack(spacing: 8) {
                AccountAvatarView(account: account, size: 22, avatarService: avatarService)
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.displayName ?? account.provider.displayName)
                        .font(.callout)
                        .lineLimit(1)
                        .foregroundStyle(isActive ? Color.accentColor : .primary)
                    Text(account.email)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Text(account.provider.protocolTag)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(SidebarRowButtonStyle(isActive: isActive))
        .contentShape(RoundedRectangle(cornerRadius: 8))
        .reportSidebarRowFrame("sidebar-row-account-\(account.id)")
        .accessibilityIdentifier("sidebar-row-account-\(account.id)")
        .contextMenu {
            Button("立即同步此账号") { onSyncAccount(account) }
            Button("重命名邮箱…") {
                renameDraft = account.displayName ?? account.provider.displayName
                accountPendingRename = account
            }
            Divider()
            Button("移除此账号…", role: .destructive) { accountPendingDelete = account }
        }
    }
}

private struct StorageHealthCardView: View {
    let stats: StorageStats?

    var body: some View {
        let physical = Double(stats?.physicalBlobBytes ?? 0)
        let logical = max(1.0, Double(stats?.logicalBlobBytes ?? 0))
        let ratio = stats == nil ? 0.72 : min(1.0, max(0.15, physical / logical))
        let formattedSize = stats == nil
            ? "本地就绪"
            : ByteCountFormatter.string(fromByteCount: Int64(stats?.physicalBlobBytes ?? 0), countStyle: .file)
        let indexLabel = stats.map { "\($0.messageCount) 封本地索引" } ?? "Tantivy 索引就绪"

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本地 Zstd 归档库")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formattedSize)
                    .font(.caption2.monospaced().weight(.medium))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: geo.size.width * ratio)
                }
            }
            .frame(height: 5)

            HStack {
                Text(indexLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                HStack(spacing: 4) {
                    Circle().fill(.green).frame(width: 6, height: 6)
                    Text("实时")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.green)
                }
            }
        }
        .padding(10)
        .background(.background.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

// MARK: - Pane 2: Mail List

private func currencySymbol(for currencyCode: String) -> String {
    switch currencyCode.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() {
    case "USD": return "$"
    case "EUR": return "€"
    case "GBP": return "£"
    case "HKD": return "HK$"
    case "JPY", "CNY", "RMB", "": return "¥"
    default: return "\(currencyCode.uppercased()) "
    }
}

struct MailListPaneView: View {
    let inboxVM: InboxViewModel
    var onReplyMessage: ((String) -> Void)? = nil
    var onReplyAllMessage: ((String) -> Void)? = nil
    var onForwardMessage: ((String) -> Void)? = nil

    private var headerTitle: (String, String) {
        switch inboxVM.selectedView {
        case .unified:
            return ("统一收件箱", "跨账号实时聚合")
        case .starred:
            return ("星标重要", "跨账号标记的重要会话")
        case .sent:
            return ("已发送", "所有通过本地发出的邮件记录")
        case .archive:
            return ("已归档", "从收件箱整理归档的邮件")
        case .trash:
            return ("废纸篓", "已移除的邮件（再次删除将彻底清理）")
        case .otp:
            return ("验证码助手", "自动提取登录/安全验证码，支持一键复制")
        case .bill:
            return ("账单与发票中心", "自动识别金额、还款日与电子发票 PDF")
        case .logistics:
            return ("物流追踪", "自动识别快递单号与派送进度")
        case let .account(accId):
            if let acc = inboxVM.accounts.first(where: { $0.id == accId }) {
                return (acc.displayName ?? acc.provider.displayName, "\(acc.email) · \(acc.provider.protocolTag)")
            }
            return ("邮箱账号", "")
        case .rules:
            return ("自动化规则", "")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(headerTitle.0)
                            .font(.headline)
                        Text(headerTitle.1)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text("\(inboxVM.filteredMessages.count) 封")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(QuickFilterChip.allCases, id: \.self) { chip in
                            let selected = inboxVM.quickFilter == chip
                            Button {
                                inboxVM.setQuickFilter(chip)
                            } label: {
                                Text(chip.title)
                                    .font(.caption)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .foregroundStyle(selected ? .white : .secondary)
                                    .background(
                                        selected ? Color.accentColor : Color.secondary.opacity(0.12),
                                        in: Capsule()
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(12)

            Divider()

            if inboxVM.filteredMessages.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.system(size: 28))
                        .foregroundStyle(.tertiary)
                    Text("当前筛选条件下暂无邮件")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    if inboxVM.nextCursor != nil {
                        Button {
                            Task { await inboxVM.loadMoreMessages() }
                        } label: {
                            HStack(spacing: 6) {
                                if inboxVM.isLoadingMore {
                                    ProgressView().controlSize(.small)
                                }
                                Text(inboxVM.isLoadingMore ? "正在加载更多…" : "加载更多历史邮件")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { listProxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(inboxVM.filteredMessages) { msg in
                                MailRowView(
                                    message: msg,
                                    account: inboxVM.accounts.first(where: { $0.id == msg.accountId }),
                                    extraction: inboxVM.extractionsByMessageId[msg.id],
                                    isSelected: inboxVM.selectedMessageId == msg.id
                                )
                                .id(msg.id)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    Task { await inboxVM.selectMessage(id: msg.id) }
                                }
                                .contextMenu {
                                    Button(msg.isRead ? "标为未读" : "标为已读") {
                                        Task { await inboxVM.toggleRead(messageId: msg.id) }
                                    }
                                    Button(msg.isStarred ? "取消星标" : "加入星标重要") {
                                        Task { await inboxVM.toggleStar(messageId: msg.id) }
                                    }
                                    Divider()
                                    if let onReplyMessage {
                                        Button("回复") { onReplyMessage(msg.id) }
                                    }
                                    if let onReplyAllMessage {
                                        Button("全部回复") { onReplyAllMessage(msg.id) }
                                    }
                                    if let onForwardMessage {
                                        Button("转发") { onForwardMessage(msg.id) }
                                    }
                                    Divider()
                                    Button("归档") {
                                        Task { await inboxVM.archiveMessage(id: msg.id) }
                                    }
                                    Button("删除", role: .destructive) {
                                        Task { await inboxVM.moveMessageToTrash(id: msg.id) }
                                    }
                                }
                                .onAppear {
                                    if msg.id == inboxVM.filteredMessages.last?.id,
                                       inboxVM.nextCursor != nil,
                                       !inboxVM.isLoadingMore {
                                        Task { await inboxVM.loadMoreMessages() }
                                    }
                                }
                            }

                            if inboxVM.nextCursor != nil {
                                Button {
                                    Task { await inboxVM.loadMoreMessages() }
                                } label: {
                                    HStack(spacing: 6) {
                                        if inboxVM.isLoadingMore {
                                            ProgressView().controlSize(.small)
                                        }
                                        Text(inboxVM.isLoadingMore ? "正在加载更多…" : "加载更多历史邮件")
                                            .font(.caption)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.bordered)
                                .padding(.top, 4)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: inboxVM.selectedMessageId) { _, newId in
                        if let newId {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                listProxy.scrollTo(newId)
                            }
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

private struct MailRowView: View {
    let message: MessageSummary
    let account: AccountConfig?
    let extraction: ExtractionResult?
    let isSelected: Bool

    var body: some View {
        let avatar = avatarVisuals(for: message.from)
        let providerColor = account?.provider.badgeColor ?? .gray

        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(avatar.color)
                    .frame(width: 32, height: 32)
                Text(avatar.initials)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    if !message.isRead {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 7, height: 7)
                    }
                    Text(message.from.name ?? message.from.address)
                        .font(.callout.weight(message.isRead ? .medium : .semibold))
                        .lineLimit(1)
                    Circle()
                        .fill(providerColor)
                        .frame(width: 7, height: 7)
                    Spacer()
                    if message.isStarred {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }
                    Text(relativeTimestamp(message.receivedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Text(message.subject)
                    .font(.callout.weight(message.isRead ? .regular : .semibold))
                    .lineLimit(1)

                Text(message.snippet)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)

                if hasBadges {
                    HStack(spacing: 6) {
                        smartPill
                        if message.hasAttachments {
                            Label("附件", systemImage: "paperclip")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 10)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isSelected ? Color.accentColor.opacity(0.35) : Color.clear, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 10))
    }

    private var hasBadges: Bool {
        extraction != nil || message.hasAttachments
    }

    @ViewBuilder
    private var smartPill: some View {
        if let extraction {
            switch extraction.data {
            case let .otp(otp):
                Text("验证码 \(otp.code)")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
            case let .bill(bill):
                Text("\(currencySymbol(for: bill.currency))\(bill.amount)")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            case let .logistics(log):
                Text(log.status ?? "派送中")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.green)
                    .lineLimit(1)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            }
        }
    }
}

// MARK: - Pane 3: Reading Pane

struct ReadingPaneView: View {
    let inboxVM: InboxViewModel
    let coreClient: any CoreClientProtocol
    let keychainStore: any KeychainStoreProtocol
    let sanitizer: HTMLSanitizer
    let onReply: (MessageDetail) -> Void
    let onReplyAll: (MessageDetail) -> Void
    let onForward: (MessageDetail) -> Void
    let onOpenAddAccount: () -> Void
    let onLoadDemoData: () -> Void

    @State private var blockRemoteImages = false
    @State private var quickReplyText = ""
    @State private var isSendingQuickReply = false
    @State private var webContentHeight: CGFloat = 320
    @State private var inlineAttachments: [InlineAttachmentPayload] = []
    @State private var cachedTrackingStrippedCount: Int = 0

    var body: some View {
        VStack(spacing: 0) {
            if let detail = inboxVM.selectedMessageDetail {
                readingToolbar(detail: detail)
                Divider()

                ScrollViewReader { scrollProxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            Color.clear
                                .frame(height: 0)
                                .id("reading-pane-top")

                            VStack(alignment: .leading, spacing: 16) {
                                headerBlock(detail: detail)

                                if let extraction = detail.extraction ?? inboxVM.extractionsByMessageId[detail.summary.id] {
                                    SmartExtractionCardView(
                                        extraction: extraction,
                                        onToast: { inboxVM.toastMessage = $0 }
                                    )
                                }

                                bodyContainer(detail: detail)

                                let downloadableAttachments = detail.attachments.filter { !($0.isInline && $0.contentId != nil) }
                                if !downloadableAttachments.isEmpty {
                                    attachmentsBlock(downloadableAttachments)
                                }
                            }
                            .padding(20)
                        }
                    }
                    .onChange(of: detail.summary.id) { _, _ in
                        webContentHeight = 320
                        inlineAttachments = []
                        scrollProxy.scrollTo("reading-pane-top", anchor: .top)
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

                Divider()
                quickReplyDock(detail: detail)
            } else if inboxVM.accounts.isEmpty && inboxVM.messages.isEmpty {
                onboardingEmptyState
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "envelope.open")
                        .font(.system(size: 32))
                        .foregroundStyle(.tertiary)
                    Text("选择一封邮件查看详情")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var onboardingEmptyState: some View {
        VStack(spacing: 16) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 40))
                .foregroundStyle(Color.accentColor)
            Text("欢迎使用 AetherMail")
                .font(.title2.weight(.semibold))
            Text("Apple Silicon 原生极速邮件客户端 · 100% 本地存储与智能提取")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("🚀 一键聚合我的邮箱", action: onOpenAddAccount)
                    .buttonStyle(.borderedProminent)
                Button("体验示例数据", action: onLoadDemoData)
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func readingToolbar(detail: MessageDetail) -> some View {
        let strippedTotal = max(Int(detail.summary.trackingPixelsStripped), cachedTrackingStrippedCount)

        return HStack(spacing: 6) {
            HStack(spacing: 7) {
                Button { onReply(detail) } label: {
                    Label("回复", systemImage: "arrowshape.turn.up.left")
                }
                .buttonStyle(.borderless)
                .help("回复")

                Button { onReplyAll(detail) } label: {
                    Label("全回", systemImage: "arrowshape.turn.up.left.2")
                }
                .buttonStyle(.borderless)
                .help("全部回复")

                Button { onForward(detail) } label: {
                    Label("转发", systemImage: "arrowshape.turn.up.right")
                }
                .buttonStyle(.borderless)
                .help("转发")

                Button {
                    Task { await inboxVM.toggleReadSelected() }
                } label: {
                    Label(detail.summary.isRead ? "未读" : "已读", systemImage: detail.summary.isRead ? "envelope.badge" : "envelope.open")
                }
                .buttonStyle(.borderless)
                .help(detail.summary.isRead ? "标为未读" : "标为已读")

                Button {
                    Task { await inboxVM.archiveSelected() }
                } label: {
                    Label("归档", systemImage: "archivebox")
                }
                .buttonStyle(.borderless)
                .help("归档（快捷键 E）")

                Button {
                    Task { await inboxVM.moveSelectedToTrash() }
                } label: {
                    Label("删除", systemImage: "trash")
                }
                .buttonStyle(.borderless)
                .help("移入废纸篓")

                Button {
                    Task { await inboxVM.toggleStarSelected() }
                } label: {
                    Label(
                        detail.summary.isStarred ? "已星标" : "星标",
                        systemImage: detail.summary.isStarred ? "star.fill" : "star"
                    )
                    .foregroundStyle(detail.summary.isStarred ? .orange : .primary)
                }
                .buttonStyle(.borderless)
                .help("星标重要")
            }
            .lineLimit(1)
            .fixedSize()
            .font(.subheadline)

            Spacer(minLength: 4)

            Toggle("屏蔽外图", isOn: $blockRemoteImages)
                .toggleStyle(.checkbox)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()

            HStack(spacing: 3) {
                Image(systemName: "checkmark.shield.fill")
                    .foregroundStyle(.green)
                Text("已拦截 \(strippedTotal)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.10), in: Capsule())
            .fixedSize()
            .help("已自动拦截 \(strippedTotal) 个隐私追踪像素")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func headerBlock(detail: MessageDetail) -> some View {
        let acc = inboxVM.accounts.first(where: { $0.id == detail.summary.accountId })
        let avatar = avatarVisuals(for: detail.summary.from)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(acc?.provider.badgeColor ?? .gray)
                        .frame(width: 7, height: 7)
                    Text("\(acc?.provider.displayName ?? "邮箱") · \(acc?.email ?? "")")
                        .font(.caption)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.08)))

                Text(detail.summary.receivedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Text(detail.summary.subject)
                .font(.title3.weight(.semibold))
                .textSelection(.enabled)

            HStack(spacing: 10) {
                ZStack {
                    Circle().fill(avatar.color).frame(width: 34, height: 34)
                    Text(avatar.initials).font(.caption.weight(.semibold)).foregroundStyle(.white)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(detail.summary.from.name ?? detail.summary.from.address)
                        .font(.callout.weight(.semibold))
                    let toLabel = detail.summary.to.isEmpty
                        ? "我"
                        : detail.summary.to.map { $0.name ?? $0.address }.joined(separator: ", ")
                    let ccLabel = detail.cc.isEmpty
                        ? ""
                        : " · 抄送 " + detail.cc.map { $0.name ?? $0.address }.joined(separator: ", ")
                    Text("<\(detail.summary.from.address)> → 发给 \(toLabel)\(ccLabel)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Divider()
        }
    }

    @ViewBuilder
    private func bodyContainer(detail: MessageDetail) -> some View {
        if let html = detail.sanitizedHtmlBody ?? detail.htmlBody, !html.isEmpty {
            SafeHTMLWebView(
                html: html,
                blockRemoteImages: blockRemoteImages,
                sanitizer: sanitizer,
                inlineAttachments: inlineAttachments,
                contentHeight: $webContentHeight
            )
            .frame(height: webContentHeight)
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
        } else {
            Text(detail.textBody ?? detail.summary.snippet)
                .font(.body)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.08)))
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
            Text("附件（点击 QuickLook 预览，或点击保存按钮导出）")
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
                                    Image(systemName: "doc.fill")
                                        .foregroundStyle(Color.accentColor)
                                    Text(att.filename)
                                        .font(.caption.weight(.medium))
                                    Text(ByteCountFormatter.string(fromByteCount: Int64(att.sizeBytes), countStyle: .file))
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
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
                                    .padding(4)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("另存为…")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.10)))
                    }
                }
            }
        }
    }

    private func quickReplyDock(detail: MessageDetail) -> some View {
        HStack(spacing: 8) {
            TextField("输入快速回复…（按 Enter 发送）", text: $quickReplyText)
                .textFieldStyle(.roundedBorder)
                .disabled(isSendingQuickReply)
                .onSubmit { sendQuickReply(detail: detail) }

            Button(isSendingQuickReply ? "发送中…" : "发送") {
                sendQuickReply(detail: detail)
            }
            .buttonStyle(.borderedProminent)
            .disabled(isSendingQuickReply || quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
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
                inboxVM.toastMessage = "快速回复已发送"
            } catch {
                let friendly = FriendlyErrorTranslator.translate(error, provider: acc?.provider ?? .customImap).summary
                inboxVM.errorMessage = "快速回复发送失败：\(friendly)"
            }
        }
    }
}

// MARK: - Smart Extraction Card

struct SmartExtractionCardView: View {
    let extraction: ExtractionResult
    let onToast: (String) -> Void

    var body: some View {
        switch extraction.data {
        case let .otp(otp):
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text("⚡ 验证码自动提取")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(Color.accentColor)
                        if let svc = otp.serviceName {
                            Text("· \(svc)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(otp.code)
                        .font(.system(size: 26, weight: .bold, design: .monospaced))
                        .tracking(3)
                        .textSelection(.enabled)
                    Text("点击右侧按钮一键复制到剪贴板")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("一键复制验证码") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(otp.code, forType: .string)
                    onToast("验证码 \(otp.code) 已复制到剪贴板")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.accentColor.opacity(0.25)))

        case let .bill(bill):
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("🧾 账单 / 发票提取 · \(bill.merchant ?? "商户")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.orange)
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text("\(currencySymbol(for: bill.currency))\(bill.amount)")
                            .font(.system(size: 24, weight: .bold, design: .monospaced))
                        if let due = bill.dueDate {
                            Text("到期日：\(due)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                Button("复制账单金额") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bill.amount, forType: .string)
                    onToast("已复制账单金额 \(bill.amount)")
                }
                .buttonStyle(.bordered)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.orange.opacity(0.28)))

        case let .logistics(log):
            let statusStr = log.status ?? "运输中"
            let progress: Double = {
                let s = statusStr.lowercased()
                if s.contains("签收") || s.contains("送达") || s.contains("delivered") { return 1.0 }
                if s.contains("派送") || s.contains("out for") { return 0.85 }
                if s.contains("运输") || s.contains("转运") || s.contains("到达") || s.contains("transit") { return 0.55 }
                return 0.25
            }()
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("📦 物流自动提取 · \(log.carrier ?? "快递")")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.green)
                        Text(statusStr)
                            .font(.callout.weight(.semibold))
                        Text("单号：\(log.trackingNumber)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("复制单号") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(log.trackingNumber, forType: .string)
                        onToast("运单号 \(log.trackingNumber) 已复制")
                    }
                    .buttonStyle(.bordered)
                }

                ProgressView(value: progress)
                    .tint(.green)
                HStack {
                    Text("已揽收")
                        .fontWeight(progress <= 0.35 ? .semibold : .regular)
                        .foregroundStyle(progress <= 0.35 ? .primary : .secondary)
                    Spacer()
                    Text("干线运输")
                        .fontWeight(progress > 0.35 && progress < 0.8 ? .semibold : .regular)
                        .foregroundStyle(progress > 0.35 && progress < 0.8 ? .primary : .secondary)
                    Spacer()
                    Text("派送中")
                        .fontWeight(progress >= 0.8 && progress < 1.0 ? .semibold : .regular)
                        .foregroundStyle(progress >= 0.8 && progress < 1.0 ? .primary : .secondary)
                    Spacer()
                    Text("已签收")
                        .fontWeight(progress >= 1.0 ? .semibold : .regular)
                        .foregroundStyle(progress >= 1.0 ? .primary : .secondary)
                }
                .font(.caption2)
            }
            .padding(14)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.green.opacity(0.28)))
        }
    }
}
