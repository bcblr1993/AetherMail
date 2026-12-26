import AppKit
import SwiftUI

// MARK: - Sidebar Hit-Testing Frame Preference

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
    var cornerRadius: CGFloat = AetherRadius.sm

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
            .background(fillColor, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .onHover { isHovered = $0 }
    }

    private var fillColor: Color {
        if isActive {
            return configuration.isPressed
                ? Color.accentColor.opacity(0.20)
                : AetherPalette.activeSurface
        }
        if configuration.isPressed {
            return Color.primary.opacity(0.09)
        }
        if isHovered {
            return AetherPalette.hoverSurface
        }
        return .clear
    }
}

// MARK: - Pane 1: Calm, Decluttered Sidebar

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
    var scheduledSends: [ScheduledSendItem] = []
    var onSendScheduledNow: (String) -> Void = { _ in }
    var onCancelScheduledToDraft: (String) -> Void = { _ in }

    @State private var accountPendingRename: AccountConfig?
    @State private var renameDraft = ""
    @State private var accountPendingDelete: AccountConfig?
    @State private var showScheduledPopover = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    sidebarSection(title: "邮箱") {
                        sidebarRow(
                            view: .unified,
                            title: "统一收件箱",
                            icon: "tray",
                            activeIcon: "tray.fill",
                            count: inboxVM.unifiedCount,
                            showZero: false
                        )
                        sidebarRow(
                            view: .starred,
                            title: "星标重要",
                            icon: "star",
                            activeIcon: "star.fill",
                            count: inboxVM.starredCount
                        )
                        if inboxVM.snoozedCount > 0 || inboxVM.selectedView == .snoozed {
                            sidebarRow(
                                view: .snoozed,
                                title: "待办提醒",
                                icon: "clock",
                                activeIcon: "clock.fill",
                                count: inboxVM.snoozedCount
                            )
                        }
                        sidebarRow(
                            view: .sent,
                            title: "已发送",
                            icon: "paperplane",
                            activeIcon: "paperplane.fill",
                            count: inboxVM.sentCount
                        )
                        sidebarRow(
                            view: .archive,
                            title: "已归档",
                            icon: "archivebox",
                            activeIcon: "archivebox.fill",
                            count: inboxVM.archiveCount
                        )
                        sidebarRow(
                            view: .trash,
                            title: "废纸篓",
                            icon: "trash",
                            activeIcon: "trash.fill",
                            count: inboxVM.trashCount
                        )
                    }

                    sidebarSection(title: "智能分类") {
                        sidebarRow(
                            view: .otp,
                            title: "验证码",
                            icon: "key",
                            activeIcon: "key.fill",
                            count: inboxVM.otpCount
                        )
                        sidebarRow(
                            view: .bill,
                            title: "账单发票",
                            icon: "doc.text",
                            activeIcon: "doc.text.fill",
                            count: inboxVM.billCount
                        )
                        sidebarRow(
                            view: .logistics,
                            title: "物流追踪",
                            icon: "shippingbox",
                            activeIcon: "shippingbox.fill",
                            count: inboxVM.inTransitLogisticsCount
                        )
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text("账号")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.tertiary)
                            Spacer()
                            Button(action: onOpenAddAccount) {
                                Image(systemName: "plus")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("添加邮箱账号")
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 2)

                        if inboxVM.accounts.isEmpty {
                            Button(action: onOpenAddAccount) {
                                HStack(spacing: 6) {
                                    Image(systemName: "plus.circle")
                                        .font(.caption)
                                    Text("添加邮箱账号")
                                        .font(.callout)
                                }
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(inboxVM.accounts) { account in
                                accountRow(account)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HairlineDivider()

            VStack(spacing: 6) {
                if inboxVM.isBackfillingHistory || inboxVM.isBackfillPaused {
                    HStack(spacing: 6) {
                        if inboxVM.isBackfillingHistory {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "pause.circle")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Text(inboxVM.isBackfillPaused
                             ? "历史同步已暂停 (\(inboxVM.backfillFetchedTotal))"
                             : "同步历史中 (\(inboxVM.backfillFetchedTotal))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        Button(inboxVM.isBackfillPaused ? "继续" : "暂停", action: onToggleBackfillPause)
                            .buttonStyle(.borderless)
                            .font(.caption2.weight(.medium))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.xs, style: .continuous))
                }

                if !scheduledSends.isEmpty {
                    Button {
                        showScheduledPopover.toggle()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "clock.badge.checkmark")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 18)
                            Text("定时发送队列")
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text("\(scheduledSends.count)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AetherPalette.activeSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .popover(isPresented: $showScheduledPopover, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("待发送定时邮件 (\(scheduledSends.count))")
                                .font(.callout.weight(.semibold))
                            HairlineDivider()
                            ForEach(scheduledSends) { item in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(item.compose.subject.isEmpty ? "(无主题)" : item.compose.subject)
                                        .font(.caption.weight(.medium))
                                        .lineLimit(1)
                                    Text("收件人：\(item.compose.to.map(\.address).joined(separator: ", "))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text("预计发送：\(item.scheduledAt.formatted(date: .abbreviated, time: .shortened))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(Color.accentColor)
                                    if let err = item.lastError {
                                        Text("上次尝试失败：\(err)")
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                    }
                                    HStack(spacing: 8) {
                                        Button("立即发送") {
                                            onSendScheduledNow(item.id)
                                        }
                                        .controlSize(.mini)
                                        .buttonStyle(.borderedProminent)
                                        Button("取消转草稿") {
                                            onCancelScheduledToDraft(item.id)
                                        }
                                        .controlSize(.mini)
                                        .buttonStyle(.bordered)
                                    }
                                    .padding(.top, 2)
                                }
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                            }
                        }
                        .padding(14)
                        .frame(width: 300)
                    }
                }

                Button {
                    Task { await inboxVM.selectView(.rules) }
                } label: {
                    let isActive = inboxVM.selectedView == .rules
                    HStack(spacing: 8) {
                        Image(systemName: isActive ? "slider.horizontal.3" : "slider.horizontal.3")
                            .font(.system(size: 13))
                            .foregroundStyle(isActive ? Color.accentColor : .secondary)
                            .frame(width: 18)
                        Text("自动化规则")
                            .font(.callout)
                            .fontWeight(isActive ? .semibold : .regular)
                            .foregroundStyle(isActive ? Color.accentColor : .primary)
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if rulesVM.enabledRulesCount > 0 {
                            Text("\(rulesVM.enabledRulesCount)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(isActive ? Color.accentColor : .secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                }
                .buttonStyle(SidebarRowButtonStyle(isActive: inboxVM.selectedView == .rules))
                .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                .reportSidebarRowFrame("sidebar-row-rules")
                .accessibilityIdentifier("sidebar-row-rules")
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
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 10)
                .padding(.bottom, 3)
            content()
        }
    }

    private func sidebarAccessibilityId(for view: SidebarView) -> String {
        switch view {
        case .unified: return "sidebar-row-unified"
        case .starred: return "sidebar-row-starred"
        case .snoozed: return "sidebar-row-snoozed"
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
        activeIcon: String,
        count: Int,
        showZero: Bool = false
    ) -> some View {
        let isActive = inboxVM.selectedView == view
        return Button {
            Task { await inboxVM.selectView(view) }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isActive ? activeIcon : icon)
                    .font(.system(size: 13))
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
                    .frame(width: 18)
                Text(title)
                    .font(.callout)
                    .fontWeight(isActive ? .semibold : .regular)
                    .foregroundStyle(isActive ? Color.accentColor : .primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if count > 0 || showZero {
                    Text("\(count)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(isActive ? Color.accentColor : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
        }
        .buttonStyle(SidebarRowButtonStyle(isActive: isActive))
        .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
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
                AccountAvatarView(account: account, size: 20, avatarService: avatarService)
                VStack(alignment: .leading, spacing: 1) {
                    Text(account.displayName ?? account.provider.displayName)
                        .font(.callout)
                        .fontWeight(isActive ? .semibold : .regular)
                        .lineLimit(1)
                        .foregroundStyle(isActive ? Color.accentColor : .primary)
                    Text(account.email)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
        }
        .buttonStyle(SidebarRowButtonStyle(isActive: isActive))
        .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
        .reportSidebarRowFrame("sidebar-row-account-\(account.id)")
        .accessibilityIdentifier("sidebar-row-account-\(account.id)")
        .help("\(account.displayName ?? account.provider.displayName) · \(account.email)")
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
