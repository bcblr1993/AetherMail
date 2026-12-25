import SwiftUI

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
            VStack(alignment: .leading, spacing: 20) {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("自动化规则")
                            .font(.system(size: 18, weight: .semibold))
                        Text("新邮件到达时自动分类、打标或归档")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("新建规则") {
                        resetRuleForm()
                        showCreateSheet = true
                    }
                    .buttonStyle(.borderedProminent)

                    if !rulesVM.rules.isEmpty {
                        Button("应用到历史邮件") {
                            Task {
                                await rulesVM.runAllEnabledBackfill()
                                await onBackfillApplied()
                            }
                        }
                        .buttonStyle(.bordered)
                        .disabled(rulesVM.rules.filter(\.enabled).isEmpty || rulesVM.isBackfilling)
                    }
                }

                if rulesVM.isBackfilling {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在处理历史邮件：已扫描 \(rulesVM.backfillScannedCount) 封，命中 \(rulesVM.backfillMatchedCount) 封")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.sm, style: .continuous))
                }

                if rulesVM.rules.isEmpty {
                    emptyRulesState
                } else {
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
            }
            .padding(26)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .sheet(isPresented: $showCreateSheet) {
            ruleEditorSheet
        }
    }

    private var emptyRulesState: some View {
        VStack(spacing: 14) {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text("还没有自动化规则")
                .font(.callout.weight(.medium))
            Text("可一键启用常用规则，或点击右上角自定义条件")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Button("验证码自动归档") {
                    Task {
                        await rulesVM.createRule(
                            name: "验证码自动归档",
                            condition: RuleConditionGroup(
                                op: .and,
                                predicates: [RulePredicate(field: .category, operatorKind: .equals, value: "otp")]
                            ),
                            actions: [.addLabel(label: "验证码"), .moveToFolder(folderRole: .archive, folderName: "Archive")]
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("订阅推广静默已读") {
                    Task {
                        await rulesVM.createRule(
                            name: "订阅简报静默已读",
                            condition: RuleConditionGroup(
                                op: .and,
                                predicates: [RulePredicate(field: .header("List-Unsubscribe"), operatorKind: .isTrue, value: "true")]
                            ),
                            actions: [.markRead, .skipNotification],
                            stopProcessing: true
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 56)
        .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.lg, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AetherRadius.lg, style: .continuous)
                .stroke(AetherPalette.hairline, lineWidth: 0.5)
        )
    }

    private var ruleEditorSheet: some View {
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
                Button("保存") {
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
        .frame(width: 440)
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
            case .markRead: newActionKind = .markRead
            case .star: newActionKind = .star
            case .moveToFolder: newActionKind = .archive
            case .skipNotification: newActionKind = .skipNotification
            case .markSpam: newActionKind = .markSpam
            case .setCategory: newActionKind = .addLabel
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
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    Text("优先级 #\(rule.priority)\(rule.stopProcessing ? " · 命中后终止" : "")")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { rule.enabled },
                    set: { _ in onToggle() }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            HStack(spacing: 6) {
                Text(conditionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Image(systemName: "arrow.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(actionSummary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }

            HairlineDivider()

            HStack(spacing: 12) {
                Button("预演", action: onDryRun)
                Button("补跑", action: onApplyNow)
                Button("编辑", action: onEdit)
                Spacer()
                Button("删除", role: .destructive, action: onDelete)
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(14)
        .background(AetherPalette.subtleSurface, in: RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: AetherRadius.md, style: .continuous)
                .stroke(AetherPalette.hairline, lineWidth: 0.5)
        )
    }

    private var conditionSummary: String {
        let preds = rule.condition.predicates
        if !preds.isEmpty {
            let joiner = rule.condition.op == .and ? " 且 " : " 或 "
            return preds.map { pred in
                if pred.operatorKind == .isTrue { return "\(fieldLabel(pred.field))" }
                if pred.operatorKind == .isFalse { return "非 \(fieldLabel(pred.field))" }
                return pred.value.isEmpty ? fieldLabel(pred.field) : "\(fieldLabel(pred.field)): \(pred.value)"
            }.joined(separator: joiner)
        }
        return "组合条件"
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
            case .markRead: return "已读"
            case .star: return "星标"
            case let .addLabel(label): return "标「\(label)」"
            case .moveToFolder: return "归档"
            case .setCategory: return "分类"
            case .skipNotification: return "静音"
            case .markSpam: return "垃圾邮件"
            }
        }.joined(separator: " + ")
    }
}
