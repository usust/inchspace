import AppKit
import SwiftUI

/// A local, disposable editor for a pinned package requirement list.
struct PythonPackageRequirementsView: View {
    let snapshot: PythonPackageSnapshot
    let environmentName: String
    @Environment(\.dismiss) private var dismiss
    @State private var draft = PythonRequirementsDraft()
    @State private var lineCount: Int?
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle("核对固定版本清单", subtitle: environmentName, subtitleLineLimit: 1).help(environmentName)
            Text("完整快照 \(snapshot.packages.count) 个包 · \(snapshot.fetchedAt.formatted(date: .abbreviated, time: .standard))")
                .font(.callout).monospacedDigit().foregroundStyle(.secondary)
            if let report = draft.report {
                PythonRequirementsResults(report: report, edit: { draft.cancel() }, close: close).id(report.id)
            } else {
                editor
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: 540, height: 460)
        .task(id: draft.checkID) { [id = draft.checkID, text = draft.input] in
            guard let id else { return }
            do {
                let result = try await PythonPackageRequirements.check(text, against: snapshot, revision: id)
                guard !Task.isCancelled else { return }
                draft.accept(result, against: snapshot)
            } catch {
                guard !Task.isCancelled else { return }
                draft.fail(error.localizedDescription, id: id)
            }
        }
        .onDisappear { draft = PythonRequirementsDraft() }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text("每行填写 name==version，忽略空行和整行 # 注释。按 PEP 503 规范化名称，版本逐字比较（1.0 与 1.0.0 不同）。不联网、不安装或修改依赖。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ToolboxTextEditor(text: Binding(get: { draft.input }, set: { draft.edit($0); lineCount = nil }),
                              label: "固定版本清单")
                .focused($editing)
                .onAppear { editing = true }
                .padding(AppTokens.inlineGap)
                .frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
                .accessibilityHint("粘贴或输入固定版本清单，每行一个模块")
            HStack {
                Text("\(draft.input.utf8.count) 字节")
                if let lineCount { Text("· \(lineCount) 行") }
                Spacer(minLength: 0)
                Text("上限 2 MiB / 1 万行（含空行和注释）")
            }
            .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            .task(id: draft.input) { [text = draft.input] in
                let count = await PythonRequirementsDraft.lines(in: text)
                if !Task.isCancelled { lineCount = count }
            }
            if let error = draft.error {
                Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: AppTokens.inlineGap) {
                if draft.checkID != nil { ProgressView("正在核对…").controlSize(.small) }
                Spacer(minLength: 0)
                Button("取消", action: close)
                if draft.checkID != nil {
                    Button("取消核对") { draft.cancel() }.help("停止核对并保留草稿")
                } else {
                    Button("开始核对") {
                        guard !PythonRequirementsDraft.composing else { return }
                        draft.begin()
                    }.buttonStyle(.borderedProminent).disabled(draft.input.isEmpty)
                }
            }
        }
        .onExitCommand {
            guard !PythonRequirementsDraft.composing else { return }
            if draft.checkID != nil { draft.cancel() } else { close() }
        }
    }

    private func close() {
        draft = PythonRequirementsDraft()
        dismiss()
    }
}

struct PythonRequirementsDraft {
    private(set) var input = ""
    private(set) var checkID: UUID?
    private(set) var report: PythonPackageRequirements.Report?
    private(set) var error: String?

    static var composing: Bool { (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true }

    mutating func edit(_ value: String) {
        cancel()
        input = value
    }

    mutating func cancel() {
        checkID = nil
        report = nil
        error = nil
    }

    mutating func begin() {
        guard !input.isEmpty, checkID == nil else { return }
        error = nil
        checkID = UUID()
    }

    mutating func accept(_ result: PythonPackageRequirements.Report, against snapshot: PythonPackageSnapshot) {
        guard let checkID, result.matches(snapshot, revision: checkID) else { return }
        self.checkID = nil
        if result.supportedLineCount == 0 && result.unsupportedLineCount == 0 {
            error = "清单中只有空行或注释，请填写 name==version。"
        } else {
            report = result
        }
    }

    mutating func fail(_ message: String, id: UUID) {
        guard checkID == id else { return }
        checkID = nil
        error = message
    }

    /// Count physical lines including blanks. A final CR, LF or CRLF terminates the last line.
    @concurrent static func lines(in text: String) async -> Int? {
        let bytes = text.utf8
        guard bytes.count <= PythonPackageRequirements.byteLimit else { return nil }
        let start = bytes.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        var previous: UInt8?
        var count = 0
        for (index, byte) in bytes.dropFirst(start).enumerated() {
            if index.isMultiple(of: 4096), Task.isCancelled { return nil }
            if byte == 13 || (byte == 10 && previous != 13) { count += 1 }
            previous = byte
        }
        if let previous, previous != 13, previous != 10 { count += 1 }
        return count
    }
}

struct PythonRequirementsSearch: Hashable {
    var query = "" { didSet { index = 0 } }
    var filter = PythonPackageRequirements.Filter.all { didSet { index = 0 } }
    var index = 0
    var filtered: Bool { !query.isEmpty || filter != .all }
}

private struct PythonRequirementsResults: View {
    typealias Requirements = PythonPackageRequirements
    let report: Requirements.Report
    let edit: () -> Void
    let close: () -> Void
    @State private var request = PythonRequirementsSearch()
    @State private var rendered: (request: PythonRequirementsSearch, page: Requirements.Page)?

    private var page: Requirements.Page? { rendered?.request == request ? rendered?.page : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(spacing: AppTokens.inlineGap) {
                Text("支持 \(report.supportedLineCount) 行").font(.callout).monospacedDigit()
                if report.unsupportedLineCount > 0 {
                    AppStatusBadge("未支持 \(report.unsupportedLineCount) 行", severity: .warning).fixedSize()
                    Text(report.supportedLineCount == 0 ? "没有可核对的行，仅列出行号和原因。" : "仅核对支持的行。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: AppTokens.inlineGap) {
                LocalToolSearchField(prompt: "搜索模块、版本、行号或原因", text: $request.query,
                                     findTitle: "搜索固定版本核对结果", onCancel: escape, onSubmit: {}, literalInput: true)
                Spacer(minLength: 0)
                Picker("核对结果", selection: $request.filter) {
                    ForEach(Requirements.Filter.allCases, id: \.self) { item in
                        Text("\(item.rawValue)（\(report.count(item))）").tag(item)
                    }
                }.labelsHidden().fixedSize().help("按核对结果分类，分类数量不受搜索影响")
            }
            Group {
                if let page {
                    if page.rows.isEmpty {
                        Label("没有匹配项，请清除搜索或更换分类。", systemImage: "magnifyingglass").foregroundStyle(.secondary)
                    } else {
                        requirementsList(page.rows).id(request)
                    }
                } else {
                    ProgressView("正在筛选…").controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
            .task(id: request) { [request] in
                let result = try? await report.page(request.index, filter: request.filter, query: request.query)
                guard let result, !Task.isCancelled, self.request == request else { return }
                rendered = (request, result)
            }
            pageFooter
            HStack(spacing: AppTokens.inlineGap) {
                Button("返回编辑", action: edit)
                Spacer(minLength: 0)
                if report.count(.extra) > 0 {
                    Text("额外包可能来自间接依赖或共享环境。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Button("完成", action: close)
            }
        }
        .searchSheetEscape(perform: escape)
    }

    private func requirementsList(_ rows: [Requirements.Row]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                ForEach(rows) { row in
                    if row.id != rows.first?.id { Divider() }
                    let value = PythonRequirementDescription(row)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
                            AppStatusBadge(row.kind.rawValue, severity: severity(row.kind)).fixedSize()
                            Text(verbatim: row.title).font(.callout.weight(.medium)).lineLimit(1).help(row.title)
                            Spacer(minLength: 0)
                            if let lines = value.lines { Text(lines).font(.caption.monospaced()).foregroundStyle(.secondary).fixedSize() }
                        }
                        if let reason = row.reason { Text(verbatim: reason).font(.caption).foregroundStyle(.secondary) }
                        if let required = value.required { detail("清单", required) }
                        if let installed = value.installed { detail("环境", installed) }
                    }
                    .padding(.vertical, 3)
                    .accessibilityElement(children: .ignore).accessibilityLabel(value.label)
                }
            }.padding(AppTokens.rowGap)
        }.accessibilityLabel("固定版本核对结果")
    }

    private func detail(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(label).font(.caption).foregroundStyle(.secondary).fixedSize()
            Text(verbatim: text).font(.caption.monospaced()).lineLimit(2).help(text)
        }
    }

    private var pageFooter: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if let page {
                Text(request.filtered ? "匹配 \(page.count) / \(report.count()) 项" : "共 \(page.count) 项")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            if !request.query.isEmpty {
                Button("清除搜索") { request.query = "" }.buttonStyle(.link)
            } else if request.filtered {
                Button("清除筛选") { request = PythonRequirementsSearch() }.buttonStyle(.link)
            }
            Spacer(minLength: 0)
            if let page, page.pages > 1 {
                Button("上一页") { request.index = max(0, page.index - 1) }.disabled(page.index == 0)
                    .keyboardShortcut(.pageUp, modifiers: .command).help("上一页（⌘Page Up）")
                Text("\(page.index + 1)/\(page.pages) 页").font(.callout).monospacedDigit()
                Button("下一页") { request.index = min(page.pages - 1, page.index + 1) }.disabled(page.index + 1 >= page.pages)
                    .keyboardShortcut(.pageDown, modifiers: .command).help("下一页（⌘Page Down）")
            }
        }.frame(minHeight: 24)
    }

    private func escape() {
        guard !PythonRequirementsDraft.composing else { return }
        if request.query.isEmpty { close() } else { request.query = "" }
    }

    private func severity(_ filter: Requirements.Filter) -> AppSeverity {
        switch filter {
        case .missing: .warning
        case .different: .info
        case .conflict, .unsupported: .error
        case .same: .success
        case .extra, .all: .neutral
        }
    }
}

/// Cap the label and help just like the visible text. A conflict can contain thousands of pins.
struct PythonRequirementDescription {
    let lines: String?
    let required: String?
    let installed: String?
    let label: String

    init(_ row: PythonPackageRequirements.Row) {
        func preview(_ value: String) -> String {
            let prefix = value.prefix(1024)
            return prefix.endIndex == value.endIndex ? value : String(prefix) + "…（已截断）"
        }
        let first = row.lines.prefix(4).map(String.init).joined(separator: "、")
        lines = row.lines.isEmpty ? nil : "第 \(first) 行" + (row.lines.count > 4 ? "等 \(row.lines.count) 行" : "")
        required = row.required.map(preview)
        installed = row.installed.map(preview)
        label = [row.kind.rawValue, row.title, lines, row.reason, required.map { "清单 \($0)" }, installed.map { "环境 \($0)" }]
            .compactMap { $0 }.joined(separator: "，")
    }
}
