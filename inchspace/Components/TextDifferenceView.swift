import SwiftUI

/// Shared by local text, retained run output and remote file review.
struct TextDifferenceNavigation: View {
    let diff: RemoteTextDifference
    @Binding var current: Int
    var identicalText = "两份文本完全相同"

    var body: some View {
        if diff.hunks.isEmpty {
            Label(identicalText, systemImage: "checkmark.circle").frame(maxWidth: .infinity, alignment: .leading)
        } else {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AppTokens.rowGap) { counts; Spacer(); controls }
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) { counts; controls }
            }
            .monospacedDigit()
            .background {
                FindNavigationShortcuts(enabled: diff.hunks.count > 1, move: move)
            }
        }
    }

    @discardableResult
    private func move(_ step: Int) -> Bool {
        // Repeated commands can arrive before SwiftUI redraws the disabled buttons.
        let target = current + step
        guard diff.hunks.indices.contains(target) else { return false }
        current = target
        return current == target
    }

    private var counts: some View {
        let unit = diff.segmented ? "段" : "行"
        return HStack(spacing: AppTokens.rowGap) {
            Text("+ 新增 \(diff.counts[.added, default: 0]) \(unit)").foregroundStyle(.green)
            Text("− 删除 \(diff.counts[.removed, default: 0]) \(unit)").foregroundStyle(.red)
            Text("~ 更改 \(diff.counts[.changed, default: 0]) \(unit)").foregroundStyle(.orange)
        }.fixedSize()
    }

    private var controls: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Text("第 \(current + 1) / \(diff.hunks.count) 处")
                .accessibilityLabel("第 \(current + 1) 处差异，共 \(diff.hunks.count) 处")
            ControlGroup {
                Button("上一处", systemImage: "chevron.up") { move(-1) }
                    .disabled(current == 0).help("上一处（⇧⌘G）")
                Button("下一处", systemImage: "chevron.down") { move(1) }
                    .disabled(current + 1 >= diff.hunks.count).help("下一处（⌘G）")
            }.labelStyle(.iconOnly)
        }.fixedSize()
    }
}

struct TextDifferenceLegend: View {
    let diff: RemoteTextDifference

    var body: some View {
        let legend = diff.segmented ? "长文本按约 1 KiB 分段对比。↵ 表示换行，␍ 表示回车。" : "↵ 表示空行，␍ 表示回车。"
        Text(legend + (diff.escapesLiteralMarkers ? TextDifferenceRows.literalMarkerHint : ""))
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

struct TextDifferenceRows: View {
    let diff: RemoteTextDifference
    let target: Int?

    static let literalMarkerHint = "⟦␍⟧ 和 ⟦↵⟧ 表示原文中的符号，⟦⟦ 表示原文中的 ⟦。"

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(diff.rows) { row in line(row).id(row.id) }
                }.textSelection(.enabled)
            }
            .clipShape(.rect(cornerRadius: AppTokens.radiusCard)).appSurface()
            .onChange(of: target, initial: true) { _, id in
                if let id { proxy.scrollTo(id, anchor: .center) }
            }
        }
    }

    private func line(_ row: RemoteTextDifference.Row) -> some View {
        HStack(alignment: .top, spacing: 0) {
            cell(diff.remote, at: row.remote, isLocal: false, kind: row.kind)
            Divider()
            cell(diff.local, at: row.local, isLocal: true, kind: row.kind)
        }.background(row.kind == .same ? .clear : Color.accentColor.opacity(0.025))
            .overlay { if target == row.id { Rectangle().strokeBorder(Color.accentColor, lineWidth: 1) } }
    }

    private func cell(_ lines: [String], at index: Int?, isLocal: Bool, kind: RemoteTextDifference.Kind) -> some View {
        let tint: Color = isLocal ? .green : .red
        let changed = index != nil && kind != .same
        return HStack(alignment: .top, spacing: 5) {
            Text(index.map { String($0 + 1) } ?? "").frame(width: 44, alignment: .trailing).foregroundStyle(.secondary)
            Text(changed ? (isLocal ? "+" : "−") : " ").foregroundStyle(tint)
            Text(verbatim: index.map { lines[$0].isEmpty ? "↵" : lines[$0] } ?? " ")
                .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
        }.padding(.vertical, 3).padding(.trailing, 5).font(.system(.callout, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(changed ? tint.opacity(0.12) : Color.clear)
    }
}
