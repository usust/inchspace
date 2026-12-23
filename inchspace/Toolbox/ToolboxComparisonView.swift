import SwiftUI

struct ToolboxComparisonView: View {
    let model: ToolboxComparison

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            if let error = model.error { AppBanner(error, severity: .error) }
            if let diff = model.difference {
                result(diff)
            } else {
                HStack(spacing: AppTokens.inlineGap) {
                    Text("逐字节对比，包含空格和换行。每侧最多 2 MiB。")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    if model.processing {
                        ProgressView().controlSize(.small).accessibilityLabel("正在对比文本")
                        Button("取消", action: model.cancel).keyboardShortcut(.cancelAction)
                    } else {
                        Button("对调", systemImage: "arrow.left.arrow.right", action: model.swap)
                            .disabled(!model.canCompare).help("交换原文与新文本")
                        Button("开始对比") { model.compare() }
                            .keyboardShortcut(.return, modifiers: .command).buttonStyle(.borderedProminent)
                            .disabled(!model.canCompare).help("对比两侧文本（⌘Return）")
                    }
                }
                HStack(spacing: AppTokens.cardPadding) {
                    editor(.original, title: "原文")
                    editor(.revised, title: "新文本")
                }
            }
        }
    }

    private func editor(_ side: ToolboxComparison.Side, title: String) -> some View {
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

    @ViewBuilder private func result(_ diff: RemoteTextDifference) -> some View {
        HStack(spacing: AppTokens.cardPadding) {
            Button("返回编辑", systemImage: "chevron.backward", action: model.edit)
            TextDifferenceNavigation(diff: diff, current: Binding(
                get: { model.current }, set: { model.move(by: $0 - model.current) }
            ))
        }
        HStack(spacing: 0) {
            Text("原文").frame(maxWidth: .infinity, alignment: .leading)
            Text("新文本").frame(maxWidth: .infinity, alignment: .leading)
        }.font(.headline).padding(.horizontal, AppTokens.inlineGap)
        TextDifferenceRows(diff: diff, target: model.target)
        TextDifferenceLegend(diff: diff)
    }
}
