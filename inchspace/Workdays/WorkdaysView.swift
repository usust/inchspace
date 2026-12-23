import AppKit
import SwiftUI

/// Both calculations use the same weekly schedule and temporary exceptions.
struct WorkdaysView: WorkspacePage {
    private let model: WorkdaysModel
    private let pasteboard: () -> NSPasteboard

    init(model: WorkdaysModel, pasteboard: @escaping () -> NSPasteboard = { .general }) {
        self.model = model
        self.pasteboard = pasteboard
    }

    var pageContent: some View {
        AppPage(.browser) {
            WorkdaysEditor(model: model, pasteboard: pasteboard)
        }
        .appWindowToolbar(.workdays, subtitle: "按自定义休息日统计工作日或推算日期") {
            Button("重置", systemImage: "arrow.counterclockwise", action: model.reset)
                .disabled(model.processing)
                .help("重置两种计算的日期、工作日数和休息安排，保留当前模式")
        }
        .onDisappear { model.leave() }
    }
}

struct WorkdaysWeekday: Identifiable {
    let id: Int
    let name: String
    let selected: Bool

    var symbol: String { selected ? "checkmark.circle.fill" : "circle" }
    var accessibilityValue: String { selected ? "休息日" : "工作日" }

    static func week(restDays: Set<Int>) -> [Self] {
        ["周一", "周二", "周三", "周四", "周五", "周六", "周日"].enumerated().map { index, name in
            Self(id: index + 1, name: name, selected: restDays.contains(index + 1))
        }
    }
}

private struct WorkdaysEditor: View {
    @Bindable var model: WorkdaysModel
    let pasteboard: () -> NSPasteboard

    private var weekdays: [WorkdaysWeekday] { WorkdaysWeekday.week(restDays: model.restWeekdays) }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Picker("计算方式", selection: $model.mode) {
                    ForEach(WorkdaysModel.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer(minLength: 0)
                if !model.hasResult {
                    Text("1900–2199 年 · YYYY-MM-DD").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let projection = model.projection {
                result(projection.summary, projection: projection)
            } else if let output = model.output {
                result(output)
            } else {
                header
                editor
            }
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
        .frame(maxWidth: AppTokens.formWidth, maxHeight: .infinity, alignment: .top)
        .task(id: model.feedback?.id) {
            guard let feedback = model.feedback else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            model.clearFeedback(feedback.id)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            switch model.mode {
            case .range: rangeFields
            case .projection: projectionFields
            }
            Text("每周休息日").font(.headline)
            HStack(spacing: 4) {
                ForEach(weekdays) { day in
                    Button {
                        model.toggleRest(day.id)
                    } label: {
                        Label(day.name, systemImage: day.symbol)
                            .labelStyle(.titleAndIcon).frame(minWidth: 42, minHeight: 28)
                    }
                    .buttonStyle(.bordered)
                    .tint(day.selected ? .accentColor : .secondary)
                    .background(day.selected ? Color.accentColor.opacity(0.14) : .clear,
                                in: .rect(cornerRadius: AppTokens.radiusControl))
                    .accessibilityAddTraits(day.selected ? .isSelected : [])
                    .accessibilityLabel(day.name)
                    .accessibilityValue(day.accessibilityValue)
                    .help(day.selected ? "取消\(day.name)的休息日设置" : "将\(day.name)设为休息日")
                    .disabled(model.processing)
                }
            }
        }
    }

    @ViewBuilder private var rangeFields: some View {
        HStack(alignment: .bottom, spacing: AppTokens.inlineGap) {
            dateField("开始日期", text: model.startBinding)
            Button("交换", systemImage: "arrow.left.arrow.right", action: model.swapDates)
                .labelStyle(.titleAndIcon).buttonStyle(.bordered)
                .disabled(model.processing)
                .help("只交换开始和结束日期，保留两端是否计入的选项")
            dateField("结束日期", text: model.endBinding)
        }
        HStack(spacing: AppTokens.rowGap) {
            Toggle("含开始日", isOn: $model.includeStart)
            Toggle("含结束日", isOn: $model.includeEnd)
            if model.reversed {
                Label("开始日期较晚，请交换或修改日期。", systemImage: "arrow.left.arrow.right")
                    .foregroundStyle(.orange)
            }
        }
        .toggleStyle(.checkbox).font(.callout)
    }

    @ViewBuilder private var projectionFields: some View {
        HStack(alignment: .bottom, spacing: AppTokens.rowGap) {
            dateField("基准日期", text: model.baseBinding)
            VStack(alignment: .leading, spacing: 4) {
                Text("推算方向").font(.callout)
                Picker("推算方向", selection: $model.direction) {
                    Text("往后（更晚）").tag(WorkdayCalculator.Direction.forward)
                    Text("往前（更早）").tag(WorkdayCalculator.Direction.backward)
                }.labelsHidden().frame(width: 122)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("工作日数（1–100000）").font(.callout)
                TextField("工作日数", text: model.countBinding)
                    .textFieldStyle(.roundedBorder).monospacedDigit().labelsHidden()
                    .id(model.editorID).frame(width: 128)
            }
        }
        HStack(spacing: AppTokens.rowGap) {
            Toggle("计入基准日", isOn: $model.includeBase).toggleStyle(.checkbox).font(.callout)
            Text("勾选后，基准日是工作日时算作第 1 个工作日。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text("临时日期").font(.headline)
                Spacer(minLength: 0)
                Text("每栏最多 64 KiB、2,000 行（含空行）").font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: AppTokens.rowGap) {
                multilineColumn("额外休息", prompt: "每行一个 YYYY-MM-DD", text: model.extraRestBinding)
                multilineColumn("额外上班", prompt: "每行一个 YYYY-MM-DD", text: model.extraWorkBinding)
            }
            if let error = model.error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("忽略空行和首尾空格。请勿在两栏填写同一天。范围外的日期只计数，未自动计入法定节假日。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            actionBar
        }
    }

    private var actionBar: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if model.processing {
                ProgressView("正在计算…").controlSize(.small)
                Button("取消", action: model.cancel).keyboardShortcut(.cancelAction)
            } else {
                Spacer(minLength: 0)
                Button(model.mode == .range ? "计算工作日" : "推算日期", systemImage: "calendar.badge.checkmark") {
                    guard !composing else { return }
                    _ = model.calculate()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canCalculate)
                .help("按当前规则计算（⌘Return）")
            }
        }
    }

    private func result(_ output: WorkdayCalculator.Result, projection: WorkdayCalculator.Projection? = nil) -> some View {
        let revision = model.revision
        let rest = weekdays.filter(\.selected).map(\.name)
        let copyTitle = model.feedback.map { $0.success ? "已复制" : "复制失败，请重试" } ?? "复制摘要"
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                if let projection {
                    Text("\(projection.target) \(model.targetWeekday ?? "")")
                        .font(.title2.weight(.semibold)).monospacedDigit()
                        .accessibilityLabel("目标日期 \(projection.target) \(model.targetWeekday ?? "")")
                } else {
                    Text("计算结果").font(.headline)
                }
                Spacer(minLength: 0)
                Button(copyTitle, systemImage: model.feedback?.success == true ? "checkmark" : "doc.on.doc") {
                    guard revision == model.revision, !composing else { return }
                    model.copy(revision: revision, to: pasteboard())
                }
                .disabled(model.processing || revision != model.revision)
                .labelStyle(.titleAndIcon)
                .buttonStyle(.bordered)
                .help(model.feedback?.success == true ? "摘要已复制" : "复制当前计算摘要到剪贴板")
            }
            if let projection {
                Text("从 \(model.base) \(model.direction.rawValue)第 \(output.workdays) 个工作日 · 距基准日 \(projection.elapsedDays) 天")
                    .font(.callout.monospacedDigit())
                Text(model.includeBase ? "基准日计入统计，若为工作日则算作第 1 个。" : "基准日不计入统计。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("\(model.start)（\(model.includeStart ? "含" : "不含")）至 \(model.end)（\(model.includeEnd ? "含" : "不含")）")
                    .font(.callout.monospacedDigit())
            }
            Text("每周休息日 · \(rest.isEmpty ? "无" : rest.joined(separator: "、"))")
                .font(.callout).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                metric(projection == nil ? "自然日" : "计入统计的自然日", output.totalDays, suffix: "天")
                metric("工作日", output.workdays, suffix: "天")
                metric("休息日", output.restDays, suffix: "天")
                Divider()
                metric("额外上班", output.addedWorkdays, suffix: "天")
                metric("额外休息", output.addedRestDays, suffix: "天")
                if output.unchangedCount > 0 || output.outsideCount > 0 || output.duplicateCount > 0 {
                    Text("与原规则相同 \(output.unchangedCount) 天 · 范围外 \(output.outsideCount) 天 · 重复 \(output.duplicateCount) 行")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            .padding(AppTokens.rowGap).frame(maxWidth: .infinity, alignment: .leading).appSurface()
            Text("结果只按当前自定义规则计算，未自动计入法定节假日。修改输入会清除结果。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer(minLength: 0)
                Button("返回编辑", systemImage: "chevron.backward") {
                    model.leave()
                }
                .labelStyle(.titleAndIcon).buttonStyle(.bordered)
                .help("保留当前草稿，返回编辑")
            }
        }
    }

    private func dateField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout)
            TextField(title, text: text, prompt: Text("YYYY-MM-DD"))
                .textFieldStyle(.roundedBorder).monospacedDigit().labelsHidden()
                .id(model.editorID)
                .frame(width: 128)
        }
    }

    private func multilineColumn(_ title: String, prompt: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.medium))
            ZStack(alignment: .topLeading) {
                ToolboxTextEditor(text: text, label: title)
                    .id(model.editorID).padding(8)
                if text.wrappedValue.isEmpty {
                    Text(prompt).font(.system(.callout, design: .monospaced)).foregroundStyle(.tertiary)
                        .padding(.horizontal, 9).padding(.vertical, 10).allowsHitTesting(false)
                }
            }
            .frame(minHeight: 60).appSurface()
        }
    }

    private func metric(_ title: String, _ value: Int, suffix: String) -> some View {
        LabeledContent(title) {
            Text("\(value) \(suffix)").monospacedDigit()
        }
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
}
