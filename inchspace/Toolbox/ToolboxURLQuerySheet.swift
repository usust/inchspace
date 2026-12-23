import AppKit
import SwiftUI

struct ToolboxURLQuerySheet: View {
    private typealias Audit = ToolboxURLParameterAudit
    @Environment(\.dismiss) private var dismiss
    @Environment(\.isEnabled) private var enabled
    @State private var model: ToolboxURLQueryModel
    @State private var closing = false
    @FocusState private var tableFocused: Bool

    init(model: ToolboxURLQueryModel? = nil) {
        _model = State(initialValue: model ?? ToolboxURLQueryModel())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.inlineGap) {
                AppFeatureTitle("网址参数核对", subtitle: subtitle)
                Spacer(minLength: 0)
                if model.report != nil {
                    Button("返回编辑", systemImage: "chevron.backward", action: model.edit)
                        .help("返回编辑两侧网址")
                }
            }
            if closing {
                Color.clear
            } else if model.processing {
                ProgressView("正在本机核对参数…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = model.report {
                results(report)
            } else {
                inputs
            }
            Divider()
            if !closing { actions }
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.cardPadding)
        .frame(width: 540, height: 460)
        .privacySensitive()
        .searchSheetEscape(perform: escape)
        .background { URLQueryWindow(model: model).allowsHitTesting(false) }
        .onChange(of: enabled) { _, enabled in if !enabled { model.hideValues() } }
        .onDisappear { model.leave() }
    }

    private var subtitle: String {
        guard let report = model.report else { return "每侧一条 HTTP 或 HTTPS 网址。仅在本机核对，不打开链接。" }
        let encoding = report.form ? "表单模式，+ 表示空格" : "+ 保留为加号"
        return report.b == nil ? "按 A 侧原顺序列出 · \(encoding)" : "按解码后同名键的第 N 次出现配对 · \(encoding)"
    }

    private var inputs: some View {
        @Bindable var model = model
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            if let error = model.error { AppBanner(error, severity: .error) }
            HStack(spacing: AppTokens.rowGap) {
                editor("A 侧网址", text: model.aBinding, prompt: "https://example.com/?key=1")
                editor("B 侧网址（可选）", text: model.bBinding, prompt: "留空则只列出 A 侧参数")
            }
            Text("每侧最多 32 KiB、200 项。解码后的同名键按第 N 次出现配对，忽略 # 及其后的片段。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("表单模式（+ 按空格解码）", isOn: $model.form).toggleStyle(.checkbox)
            Text("默认保留加号。百分号转义按 UTF-8 解码，%2B 在两种模式下都表示加号。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func editor(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.medium))
            ZStack(alignment: .topLeading) {
                ToolboxTextEditor(text: text, label: title).id(model.editorID).padding(8)
                if text.wrappedValue.isEmpty {
                    Text(verbatim: prompt).font(.callout.monospaced()).foregroundStyle(.tertiary)
                        .padding(.horizontal, 9).padding(.vertical, 10)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }.appSurface()
        }.frame(maxWidth: .infinity)
    }

    private var actions: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if model.processing {
                Button("取消核对", action: model.cancel)
            } else if model.report == nil {
                Button("清空", action: model.clear)
                    .disabled(model.a.isEmpty && model.b.isEmpty && !model.form && model.error == nil)
            } else if model.report?.rows.isEmpty == false {
                Text("空白和控制字符会转义显示。切换行、失焦或按 Esc 会隐藏值。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("关闭", action: close)
            if model.report == nil && !model.processing {
                Button("核对参数", systemImage: "checkmark.circle") {
                    guard !composing else { return }
                    model.compare()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canCompare).help("核对参数（⌘Return）")
            }
        }
    }

    @ViewBuilder private func results(_ report: Audit.Report) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            Text(verbatim: URLQueryRow.summary(.a, report.a))
            if let b = report.b { Text(verbatim: URLQueryRow.summary(.b, b)) }
            Spacer(minLength: 0)
            Text("共 \(report.rows.count) 行").foregroundStyle(.secondary)
        }.font(.callout.monospacedDigit())
        if report.rows.isEmpty {
            ContentUnavailableView("没有查询参数", systemImage: "list.bullet",
                                   description: Text(report.b == nil ? "A 侧网址未提供查询参数。" : "两个网址都未提供查询参数。"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Table(report.rows.map(URLQueryRow.init), selection: Binding(get: { model.selectedID }, set: { id in
                if let id { model.select(id, reportID: report.id) }
                else if model.report?.id == report.id { model.hideValues() }
            })) {
                TableColumn("参数名、出现次数和位置") { row in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: AppTokens.inlineGap) {
                            Text(verbatim: row.keyPreview).font(.body.monospaced().weight(.medium))
                                .lineLimit(1).truncationMode(.middle)
                            Text("第 \(row.occurrence) 次").font(.caption).fixedSize()
                            Spacer(minLength: 0)
                            if !row.status.isEmpty { Text(verbatim: row.status).font(.callout).fixedSize() }
                        }
                        Text(verbatim: row.positions).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    .frame(minHeight: 40).contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
            }
            .tableColumnHeaders(.hidden).environment(\.defaultMinListRowHeight, 46).appTable()
            .accessibilityLabel("查询参数，按出现顺序排列")
            .focused($tableFocused).onAppear { tableFocused = true }
            if let row = report.rows.first(where: { $0.id == model.selectedID }) {
                detail(row, report: report)
            }
        }
    }

    private func detail(_ row: Audit.Row, report: Audit.Report) -> some View {
        let revealed = model.revealedID == row.id
        let entry = URLQueryRow(row)
        let key = "参数名 · " + entry.key
        let a = value(.a, row: row, report: report)
        let b = report.b == nil ? nil : value(.b, row: row, report: report)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("第 \(row.id) 行 · 第 \(row.occurrence) 次出现").font(.headline).monospacedDigit()
                Spacer(minLength: 0)
                Button(revealed ? "隐藏本行值" : "查看本行值", systemImage: revealed ? "eye.slash" : "eye") {
                    model.toggleReveal(row.id, reportID: report.id)
                }
                .disabled(!entry.canReveal)
                .help(revealed ? "隐藏本行的值（Esc）" : "仅显示所选行中非空的值")
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: key)
                    Text(verbatim: a)
                    if let b { Text(verbatim: b) }
                }
                .font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(row.id).frame(height: 86).padding(AppTokens.inlineGap).appSurface()
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: [key, a, b].compactMap { $0 }.joined(separator: "，")))
        }.textSelection(.disabled)
    }

    private func value(_ side: Audit.Side, row: Audit.Row, report: Audit.Report) -> String {
        let entry = side == .a ? row.a : row.b
        let text = model.displayValue(side, for: row.id, reportID: report.id)
        if let text, !text.isEmpty { return "\(side.rawValue) 的值 · \(text)" }
        return "\(side.rawValue) · \(URLQueryRow.valueSummary(entry))"
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private func escape() {
        guard !composing else { return }
        if model.isRevealed { model.hideValues() }
        else if model.processing { model.cancel() }
        else { close() }
    }

    private func close() {
        closing = true
        model.leave()
        dismiss()
    }
}

/// The table only receives names and value metadata. Neither its native row
/// labels nor its implicit accessibility descriptions can expose a hidden value.
nonisolated struct URLQueryRow: Identifiable {
    typealias Audit = ToolboxURLParameterAudit
    let id: Int
    let occurrence: Int
    let key: String
    let positions: String
    let status: String
    let canReveal: Bool

    init(_ row: Audit.Row) {
        id = row.id
        occurrence = row.occurrence
        key = row.key.isEmpty ? "（空键）" : Audit.display(row.key)
        let a = Self.position(.a, row.a)
        positions = row.status == .single ? a : a + "    ·    " + Self.position(.b, row.b)
        let result: String = switch row.status {
        case .single: ""
        case .same: "值相同"
        case .different: "值不同"
        case .onlyA: "仅 A"
        case .onlyB: "仅 B"
        }
        status = row.moved ? result + " · 位置不同" : result
        canReveal = row.a?.value?.isEmpty == false || row.b?.value?.isEmpty == false
    }

    var keyPreview: String { key.count <= 88 ? key : String(key.prefix(44)) + "…" + key.suffix(44) }

    static func summary(_ side: Audit.Side, _ summary: Audit.Summary) -> String {
        let query: String = switch summary.query {
        case .absent: "无 ?"
        case .explicitEmpty: "仅有 ?，查询为空"
        case .items: "\(summary.count) 项"
        }
        return "\(side.rawValue) · \(query)" + (summary.hasFragment ? " · 已忽略 # 片段" : "")
    }

    private static func position(_ side: Audit.Side, _ entry: Audit.Entry?) -> String {
        guard let entry else { return "\(side.rawValue) 无此项" }
        return "\(side.rawValue) 第 \(entry.position) 项 · \(valueSummary(entry))"
    }

    static func valueSummary(_ entry: Audit.Entry?) -> String {
        guard let entry else { return "无此项" }
        guard let value = entry.value else { return "无等号" }
        return value.isEmpty ? "空值（0 字节）" : "\(value.utf8.count) 字节"
    }
}

private struct URLQueryWindow: NSViewRepresentable {
    let model: ToolboxURLQueryModel

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        for name in [NSWindow.didResignKeyNotification, NSWindow.willMiniaturizeNotification,
                     NSWindow.willCloseNotification, NSApplication.willResignActiveNotification,
                     NSApplication.willHideNotification] {
            NotificationCenter.default.addObserver(view, selector: #selector(Observer.change(_:)), name: name, object: nil)
        }
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.model = model }

    final class Observer: NSView {
        weak var model: ToolboxURLQueryModel?

        @objc func change(_ notification: Notification) {
            guard let window else { return }
            if let source = notification.object as? NSWindow, source !== window, source !== window.sheetParent { return }
            if notification.name == NSWindow.willCloseNotification { model?.leave() }
            else { model?.hideValues() }
        }
    }
}
