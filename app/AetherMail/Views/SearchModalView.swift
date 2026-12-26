import AppKit
import SwiftUI

// MARK: - Cmd+K Instant Search Modal

struct SearchModalView: View {
    @Bindable var searchVM: SearchViewModel
    let accounts: [AccountConfig]
    let onSelectMessage: (String) async -> Void

    @FocusState private var isInputFocused: Bool
    @State private var highlightedIndex: Int = 0

    var body: some View {
        ZStack {
            Color.black.opacity(0.38)
                .ignoresSafeArea()
                .onTapGesture { searchVM.close() }

            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                    TextField("搜索邮件、发件人、单号或发票…", text: Binding(
                        get: { searchVM.query },
                        set: { searchVM.updateQuery($0) }
                    ))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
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
                                .foregroundStyle(.tertiary)
                                .padding(4)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("清空")
                    }

                    Button("Esc") { searchVM.close() }
                        .buttonStyle(.plain)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)

                HairlineDivider()

                if searchVM.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(SearchViewModel.suggestedChips, id: \.self) { chip in
                                Button(chip) {
                                    searchVM.insertSyntaxChip(chip)
                                    Task { await searchVM.executeSearchNow() }
                                }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(AetherPalette.subtleSurface, in: Capsule())
                                .contentShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 9)
                    }
                    HairlineDivider()
                }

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
                    VStack(spacing: 6) {
                        Text(searchVM.query.isEmpty ? "输入关键词即时检索所有邮箱" : "未找到匹配「\(searchVM.query)」的邮件")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                        if searchVM.query.isEmpty {
                            Text("支持 from:发件人 · has:attachment · is:unread")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    ScrollViewReader { hitProxy in
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(Array(searchVM.results.enumerated()), id: \.element.id) { idx, hit in
                                    Button {
                                        Task {
                                            await searchVM.selectResult(hit, onJump: onSelectMessage)
                                        }
                                    } label: {
                                        SearchHitRow(
                                            hit: hit,
                                            accountName: accounts.first(where: { $0.id == hit.message.accountId })?.displayName,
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

                HairlineDivider()

                HStack {
                    Text(searchVM.results.isEmpty ? "本地全文搜索" : "找到 \(searchVM.totalHits) 封邮件")
                        .monospacedDigit()
                    Spacer()
                    Text("↑↓ 选择 · ↵ 打开 · Esc 关闭")
                }
                .font(.caption)
                .foregroundStyle(.tertiary)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
            .frame(width: 600)
            .background(
                Color(nsColor: .windowBackgroundColor).opacity(0.94),
                in: RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
            )
            .background(
                .ultraThickMaterial,
                in: RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: AetherRadius.xl, style: .continuous)
                    .stroke(AetherPalette.hairlineStrong, lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.32), radius: 26, y: 10)
            .padding(.top, 64)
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
    let accountName: String?
    let isHighlighted: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(hit.message.from.name ?? hit.message.from.address)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                if let accountName {
                    Text("· \(accountName)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                Spacer()
                Text(hit.message.receivedAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Text(highlightedAttributedString(hit.highlightedSubject ?? hit.message.subject))
                .font(.callout.weight(.medium))
                .lineLimit(1)
            Text(highlightedAttributedString(hit.highlightedSnippet))
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isHighlighted ? AetherPalette.activeSurface : Color.clear,
            in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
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
                marked.backgroundColor = Color.accentColor.opacity(0.24)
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
