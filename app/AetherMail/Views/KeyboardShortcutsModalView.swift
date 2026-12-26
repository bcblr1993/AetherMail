import SwiftUI

struct KeyboardShortcutsModalView: View {
    let onClose: () -> Void

    private let groups: [(title: String, items: [(keys: String, desc: String)])] = [
        ("导航与检索", [
            ("⌘ K", "极速全文搜索"),
            ("J / ↓", "下一封邮件"),
            ("K / ↑", "上一封邮件"),
            ("⌘ A", "全选当前列表"),
            ("Esc", "关闭弹窗 / 取消多选")
        ]),
        ("处理邮件", [
            ("N / ⌘ N", "写新邮件"),
            ("R / ⌘ R", "回复当前邮件"),
            ("⇧ ⌘ R", "全部回复"),
            ("E", "归档选中邮件"),
            ("⌘ ⌫", "移入废纸篓"),
            ("⌘ Z", "撤销归档或删除")
        ]),
        ("阅读与同步", [
            ("⌘ F", "在当前邮件正文中查找"),
            ("⌘ + / ⌘ -", "放大 / 缩小阅读文字"),
            ("⌘ 0", "恢复默认文字大小"),
            ("⌥ ⌘ R", "立即同步全部邮箱"),
            ("? / ⌘ /", "打开快捷键指南")
        ])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("键盘快捷键")
                    .font(.system(size: 15, weight: .semibold))
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(AetherPalette.subtleSurface, in: Circle())
                }
                .buttonStyle(.plain)
            }

            HairlineDivider()

            VStack(alignment: .leading, spacing: 14) {
                ForEach(groups, id: \.title) { group in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(group.title)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.tertiary)
                        ForEach(group.items, id: \.keys) { item in
                            HStack {
                                Text(item.desc)
                                    .font(.callout)
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text(item.keys)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                        }
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}
