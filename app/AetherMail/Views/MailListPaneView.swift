import AppKit
import SwiftUI

// MARK: - Pane 2: Editorial Flat Mail List

struct MailListPaneView: View {
    let inboxVM: InboxViewModel
    var onReplyMessage: ((String) -> Void)? = nil
    var onReplyAllMessage: ((String) -> Void)? = nil
    var onForwardMessage: ((String) -> Void)? = nil

    private var headerTitle: String {
        switch inboxVM.selectedView {
        case .unified: return "统一收件箱"
        case .starred: return "星标重要"
        case .sent: return "已发送"
        case .archive: return "已归档"
        case .trash: return "废纸篓"
        case .otp: return "验证码"
        case .bill: return "账单发票"
        case .logistics: return "物流追踪"
        case let .account(accId):
            if let acc = inboxVM.accounts.first(where: { $0.id == accId }) {
                return acc.displayName ?? acc.provider.displayName
            }
            return "邮箱账号"
        case .rules: return "自动化规则"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(headerTitle)
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Text("\(inboxVM.filteredMessages.count) 封")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: 4) {
                    ForEach(QuickFilterChip.allCases, id: \.self) { chip in
                        let selected = inboxVM.quickFilter == chip
                        Button {
                            inboxVM.setQuickFilter(chip)
                        } label: {
                            Text(shortLabel(for: chip))
                                .font(.caption.weight(selected ? .medium : .regular))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .foregroundStyle(selected ? .primary : .secondary)
                                .background(
                                    selected ? Color.primary.opacity(0.11) : Color.clear,
                                    in: Capsule()
                                )
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 10)

            HairlineDivider()

            if inboxVM.filteredMessages.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "tray")
                        .font(.system(size: 26, weight: .light))
                        .foregroundStyle(.tertiary)
                    Text("暂无邮件")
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
                                Text(inboxVM.isLoadingMore ? "加载中…" : "加载更早邮件")
                                    .font(.caption)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { listProxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            let items = inboxVM.filteredMessages
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, msg in
                                let isSelected = inboxVM.selectedMessageId == msg.id
                                let nextSelected = index + 1 < items.count && inboxVM.selectedMessageId == items[index + 1].id

                                MailRowView(
                                    message: msg,
                                    extraction: inboxVM.extractionsByMessageId[msg.id],
                                    isSelected: isSelected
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
                                    Button(msg.isStarred ? "取消星标" : "加入星标") {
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
                                    if msg.id == items.last?.id,
                                       inboxVM.nextCursor != nil,
                                       !inboxVM.isLoadingMore {
                                        Task { await inboxVM.loadMoreMessages() }
                                    }
                                }

                                if !isSelected && !nextSelected && index < items.count - 1 {
                                    HairlineDivider(insetLeading: 50, insetTrailing: 14)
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
                                        Text(inboxVM.isLoadingMore ? "加载中…" : "加载更早邮件")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                }
                                .buttonStyle(.plain)
                                .padding(.top, 4)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                    .onChange(of: inboxVM.selectedMessageId) { _, newId in
                        if let newId {
                            withAnimation(.easeInOut(duration: 0.14)) {
                                listProxy.scrollTo(newId)
                            }
                        }
                    }
                }
            }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private func shortLabel(for chip: QuickFilterChip) -> String {
        switch chip {
        case .all: return "全部"
        case .unread: return "未读"
        case .extracted: return "智能"
        case .attachment: return "附件"
        }
    }
}

private struct MailRowView: View {
    let message: MessageSummary
    let extraction: ExtractionResult?
    let isSelected: Bool

    var body: some View {
        let avatar = avatarVisuals(for: message.from)

        HStack(alignment: .top, spacing: 10) {
            // Left unread rail + restrained avatar
            HStack(spacing: 5) {
                Circle()
                    .fill(message.isRead ? Color.clear : Color.accentColor)
                    .frame(width: 6, height: 6)
                    .padding(.top, 11)

                ZStack {
                    Circle()
                        .fill(avatar.tint)
                        .frame(width: 28, height: 28)
                    Text(avatar.initials)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.92))
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(message.from.name ?? message.from.address)
                        .font(.system(size: 13, weight: message.isRead ? .medium : .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if message.isStarred {
                        Image(systemName: "star.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }
                    if message.hasAttachments {
                        Image(systemName: "paperclip")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                    }
                    Text(relativeTimestamp(message.receivedAt))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                Text(message.subject)
                    .font(.system(size: 12.5, weight: message.isRead ? .regular : .medium))
                    .foregroundStyle(message.isRead ? Color.primary.opacity(0.86) : Color.primary)
                    .lineLimit(1)

                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.snippet)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    if let compactTag = compactExtractionTag {
                        Spacer(minLength: 4)
                        Text(compactTag)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color.accentColor)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Color.accentColor.opacity(0.10), in: Capsule())
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 10)
        .background(
            isSelected ? AetherPalette.activeSurface : Color.clear,
            in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous)
        )
        .padding(.horizontal, 6)
        .contentShape(Rectangle())
    }

    private var compactExtractionTag: String? {
        guard let extraction else { return nil }
        switch extraction.data {
        case let .otp(otp):
            return otp.code
        case let .bill(bill):
            return "\(currencySymbol(for: bill.currency))\(bill.amount)"
        case let .logistics(log):
            return log.status?.components(separatedBy: "·").first?.trimmingCharacters(in: .whitespaces) ?? "运输中"
        }
    }
}
