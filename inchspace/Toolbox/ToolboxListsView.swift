import SwiftUI

struct ToolboxListsView: View {
    @Bindable var model: ToolboxLists
    let copied: Bool
    let copy: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(spacing: 0) {
                ViewThatFits(in: .horizontal) {
                    operations.pickerStyle(.segmented).fixedSize()
                    operations.pickerStyle(.menu).fixedSize()
                }
                Spacer(minLength: AppTokens.inlineGap)
                actions.frame(minWidth: 180, alignment: .trailing)
            }.frame(minHeight: 26)
            if let error = model.error { AppBanner(error, severity: .error) }
            if model.showingResults {
                if model.processing {
                    ProgressView("正在计算\(model.operation.rawValue)…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let output = model.output {
                    result(output)
                } else {
                    Spacer()
                }
            } else {
                let rules = "每行一项，忽略空行，区分大小写，保留空格和制表符。"
                let limits = "每侧最多 2 MiB、10 万行（含空行）。"
                ViewThatFits(in: .horizontal) {
                    Text(rules + limits).fixedSize()
                    Text(rules + "\n" + limits).fixedSize(horizontal: false, vertical: true)
                }.font(.callout).foregroundStyle(.secondary)
                HStack(spacing: AppTokens.cardPadding) {
                    editor(.a, title: "列表 A")
                    editor(.b, title: "列表 B")
                }
            }
        }
    }

    private var operations: some View {
        Picker("列表运算方式", selection: $model.operation) {
            ForEach(ToolboxListOperation.allCases, id: \.self) { operation in
                Text(operation.rawValue).tag(operation)
            }
        }.labelsHidden().disabled(model.processing && !model.showingResults)
    }

    private var actions: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if model.showingResults {
                Button("返回编辑", systemImage: "chevron.backward", action: model.edit)
                    .help("保留两侧输入，返回编辑")
                Button {
                    guard !model.processing, let output = model.output, output.count > 0 else { return }
                    copy(output.text)
                } label: {
                    Text(copied ? "已复制" : "复制结果").frame(minWidth: 52)
                }
                .disabled(model.processing || (model.output?.count ?? 0) == 0).help("复制完整运算结果")
            } else if model.processing {
                ProgressView().controlSize(.small).accessibilityLabel("正在进行列表运算")
                Button("取消", action: model.cancel).keyboardShortcut(.cancelAction)
            } else {
                Button("对调", systemImage: "arrow.left.arrow.right", action: model.swap)
                    .disabled(!model.canRun).help("交换列表 A 与列表 B")
                Button("开始运算") { model.run() }
                    .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                    .disabled(!model.canRun).help("按选定方式逐行运算（⌘Return）")
            }
        }.fixedSize()
    }

    private func editor(_ side: ToolboxLists.Side, title: String) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("粘贴", systemImage: "doc.on.clipboard") {
                    model.paste(ToolboxClipboard.text(from: NSPasteboard.general), into: side)
                }
                .disabled(model.processing).accessibilityLabel("粘贴到\(title)").help("用剪贴板文本替换\(title)")
            }.frame(height: 26)
            ToolboxTextEditor(text: model.editorBinding(for: side), label: title)
                .id(model.editorID).padding(10).appSurface()
        }
    }

    @ViewBuilder private func result(_ output: ToolboxListOperation.Output) -> some View {
        let preview = DeveloperToolbox.preview(output.text)
        HStack(spacing: AppTokens.rowGap) {
            Text("结果 \(output.count) 行").font(.headline).foregroundStyle(.primary).fixedSize()
            Spacer(minLength: 0)
            Text("A \(output.a.count) 行，重复 \(output.a.duplicates) 行").help("列表 A 的非空行数和重复行数")
            Text("B \(output.b.count) 行，重复 \(output.b.duplicates) 行").help("列表 B 的非空行数和重复行数")
        }
        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
        if output.count == 0 {
            AppEmptyState(emptyTitle, symbol: "list.bullet",
                          description: "请选择其他运算方式或返回编辑列表。")
                .frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
        } else {
            if preview.truncated {
                Text("仅显示部分内容，复制可获取完整结果。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                Text(verbatim: preview.text)
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).appSurface().id(model.operation)
            Text(orderHint)
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private var orderHint: String {
        switch model.operation {
        case .onlyA, .intersection: "按列表 A 中首次出现的顺序去重。"
        case .onlyB: "按列表 B 中首次出现的顺序去重。"
        case .union: "按首次出现顺序去重，先列出 A，再追加 B 中独有的行。"
        }
    }

    private var emptyTitle: String {
        switch model.operation {
        case .onlyA: "列表 A 没有独有的行"
        case .onlyB: "列表 B 没有独有的行"
        case .intersection: "两个列表没有相同的行"
        case .union: "两个列表都没有非空行"
        }
    }
}
