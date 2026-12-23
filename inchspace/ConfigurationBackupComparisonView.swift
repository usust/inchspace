import AppKit
import SwiftUI

struct ConfigurationBackupComparisonView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: ConfigurationBackupComparisonModel

    init(model: ConfigurationBackupComparisonModel? = nil) {
        _model = State(initialValue: model ?? ConfigurationBackupComparisonModel())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                AppFeatureTitle("对比两份备份", subtitle: "仅在本机对比共同分区，不导入或修改配置。")
                Spacer(minLength: 4)
                Button("互换", systemImage: "arrow.up.arrow.down", action: model.swap)
                    .disabled(!model.canCompare)
                    .help("互换 A 和 B，清除上次对比结果")
                Button("清空", action: model.clear)
                    .disabled(!model.isBusy && model.snapshot(.a) == nil && model.snapshot(.b) == nil && model.errorMessage == nil)
                    .help("清空两份备份和对比结果，保留磁盘上的文件")
            }
            VStack(spacing: 0) {
                source(.a)
                Divider()
                source(.b)
            }
            .padding(.horizontal, AppTokens.rowGap).appSurface()
            .disabled(model.isBusy)
            if let report = model.report {
                BackupComparisonResults(report: report, close: close).id(report.id)
            } else {
                introduction
                HStack {
                    Spacer()
                    Button("关闭", action: close).keyboardShortcut(.cancelAction)
                    if model.isBusy {
                        Button(model.loadingSide == nil ? "取消对比" : "取消读取", action: model.cancel)
                    } else {
                        Button("开始对比", action: model.compare).buttonStyle(.borderedProminent).disabled(!model.canCompare)
                    }
                }
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: AppTokens.sheetStandard, height: 480)
        .disabled(model.isChoosing)
        .background { BackupComparisonWindow(model: model).allowsHitTesting(false) }
        .onDisappear { model.leave() }
    }

    private func source(_ side: ConfigurationBackupComparisonModel.Side) -> some View {
        let snapshot = model.snapshot(side)
        let action = snapshot == nil ? "选择" : "更换"
        return HStack(spacing: AppTokens.rowGap) {
            Text(side.rawValue).font(.headline).frame(width: 18)
            if let snapshot {
                let metadata = BackupComparisonSource(snapshot, other: model.snapshot(side == .a ? .b : .a),
                                                      number: model.selectionNumber(side))
                VStack(alignment: .leading, spacing: 2) {
                    Text(metadata.title).monospacedDigit()
                    Text(metadata.detail).font(.callout).foregroundStyle(.secondary)
                }
                .padding(.vertical, 6)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("备份 \(side.rawValue)，导出于 \(metadata.title)，\(metadata.detail)")
            } else {
                Text(model.loadingSide == side ? "正在读取…" : "尚未选择备份").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Button("\(action)…") { model.choose(side) }.fixedSize()
                .accessibilityLabel("\(action)备份 \(side.rawValue)")
        }
        .frame(minHeight: 48)
    }

    private var introduction: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            if model.isBusy {
                ProgressView(model.loadingSide.map { "正在读取备份 \($0.rawValue)…" } ?? "正在对比共同分区…")
                    .frame(maxWidth: .infinity)
            } else {
                if let message = model.errorMessage { AppBanner(message, severity: .error) }
                Label("请选择两份本机 .inchspacebackup 文件，每份不超过 10 MiB。", systemImage: "doc.on.doc")
                Label("启动台入口和分组按唯一标识匹配，同名的不同入口会分开列出。", systemImage: "list.bullet")
                Label("目标网址和路径只提示是否变化，关闭后清空结果。", systemImage: "lock")
            }
        }
        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: model.isBusy ? .center : .leading)
    }

    private func close() {
        guard !model.isChoosing else { return }
        model.leave()
        dismiss()
    }
}

struct BackupComparisonSource {
    let title: String
    let detail: String

    init(_ snapshot: ConfigurationBackupComparison.Snapshot, other: ConfigurationBackupComparison.Snapshot?, number: Int?) {
        func titleFor(_ value: ConfigurationBackupComparison.Snapshot) -> String {
            let date = value.exportedAt.formatted(date: .abbreviated, time: .standard)
            return "\(date) · 版本 \(value.appVersion)"
        }
        title = titleFor(snapshot)
        let sections = ConfigurationBackup.Section.allCases.filter(snapshot.sections.contains).map(\.title).joined(separator: "、")
        // Compare the displayed time and version, including unknown versions and sub-second ties.
        if let number, other.map(titleFor) == title {
            detail = "第 \(number) 份 · \(sections)"
        } else {
            detail = sections
        }
    }
}

private struct BackupComparisonResults: View {
    typealias Comparison = ConfigurationBackupComparison
    let report: Comparison.Report
    let close: () -> Void
    @State private var request = BackupComparisonSearch()
    @State private var rendered: (request: BackupComparisonSearch, page: Comparison.Page)?

    private var page: Comparison.Page? { rendered?.request == request ? rendered?.page : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            content
            footer
        }.searchSheetEscape(perform: escape)
    }

    @ViewBuilder private var content: some View {
        if !report.onlyA.isEmpty || !report.onlyB.isEmpty {
            Label(uncompared, systemImage: "minus.circle").font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        if report.count() == 0 {
            VStack(spacing: AppTokens.inlineGap) {
                if report.shared.isEmpty {
                    Label("两份备份没有共同分区", systemImage: "square.on.square.dashed")
                    Text("请更换至少一份备份后重新对比。").foregroundStyle(.secondary)
                } else {
                    Label("共同分区未发现差异", systemImage: "equal.circle")
                    Text("已对比\(report.shared.map(\.title).joined(separator: "、"))").foregroundStyle(.secondary)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            filters
            Group {
                if let page {
                    if page.rows.isEmpty { Label("没有匹配的差异", systemImage: "magnifyingglass").foregroundStyle(.secondary) }
                    else { differences(page).id(request) }
                } else {
                    ProgressView("正在筛选…").controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
            .task(id: request) { [request] in
                let page = try? await report.page(request.index, section: request.section, filter: request.filter, query: request.query)
                guard let page, !Task.isCancelled, self.request == request else { return }
                rendered = (request, page)
            }
        }
    }

    private var footer: some View {
        HStack(spacing: AppTokens.inlineGap) {
            if let page {
                Text(request.filtered ? "匹配 \(page.count) / \(report.count()) 项" : "共 \(page.count) 项差异")
                    .font(.callout).monospacedDigit()
            }
            if !request.query.isEmpty {
                Button("清除搜索") { request.query = "" }.buttonStyle(.link)
            } else if request.filtered {
                Button("清除筛选") { request = BackupComparisonSearch() }.buttonStyle(.link)
            }
            Spacer(minLength: 0)
            if let page, page.pages > 1 {
                Button("上一页") { request.index = max(0, page.index - 1) }.disabled(page.index == 0)
                    .keyboardShortcut(.pageUp, modifiers: .command).help("上一页（⌘Page Up）")
                Text("\(page.index + 1)/\(page.pages) 页").monospacedDigit()
                Button("下一页") { request.index = min(page.pages - 1, page.index + 1) }.disabled(page.index + 1 >= page.pages)
                    .keyboardShortcut(.pageDown, modifiers: .command).help("下一页（⌘Page Down）")
            }
            Button("完成", action: close)
        }
    }

    private var uncompared: String {
        let sides = [("A", report.onlyA), ("B", report.onlyB)].compactMap { side, sections in
            sections.isEmpty ? nil : "仅 \(side) 包含\(sections.map(\.title).joined(separator: "、"))"
        }
        return "未比较分区 · " + sides.joined(separator: " · ")
    }

    private var filters: some View {
        HStack(spacing: AppTokens.inlineGap) {
            LocalToolSearchField(prompt: "搜索差异", text: $request.query, findTitle: "搜索备份差异",
                                 onCancel: escape, onSubmit: {}, literalInput: true)
            Picker("共同分区", selection: $request.section) {
                Text("全部共同分区").tag(Comparison.Section?.none)
                ForEach(report.shared) { section in
                    Text("\(section.title)（\(report.count(section: section))）").tag(Optional(section))
                }
            }.labelsHidden().fixedSize().help("分区差异总数，不受搜索影响")
            Picker("差异类型", selection: $request.filter) {
                ForEach(Comparison.Filter.allCases, id: \.self) { filter in
                    Text("\(filter.rawValue)（\(report.count(filter, section: request.section))）").tag(filter)
                }
            }.labelsHidden().fixedSize().help("所选分区的差异数量，不受搜索影响")
        }
    }

    private func differences(_ page: Comparison.Page) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                ForEach(page.rows) { row in
                    if row.id != page.rows.first?.id { Divider() }
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: AppTokens.inlineGap) {
                            Text(row.section.title).font(.callout).foregroundStyle(.secondary)
                            Text(row.title).font(.headline)
                            Spacer(minLength: 0)
                            Text(row.kind.rawValue).font(.callout.weight(.medium))
                        }
                        if !row.fields.isEmpty {
                            Text("变化字段 · \(row.fields.joined(separator: "、"))").foregroundStyle(.secondary)
                        }
                        if let a = row.a { Text(verbatim: "A  \(a)") }
                        if let b = row.b { Text(verbatim: "B  \(b)") }
                    }
                    .fixedSize(horizontal: false, vertical: true).accessibilityElement(children: .combine)
                }
            }.padding(AppTokens.rowGap)
        }.accessibilityLabel("备份差异")
    }

    private func escape() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if request.query.isEmpty { close() }
        else { request.query = "" }
    }
}

struct BackupComparisonSearch: Hashable {
    var section: ConfigurationBackup.Section? { didSet { index = 0 } }
    var filter = ConfigurationBackupComparison.Filter.all { didSet { index = 0 } }
    var query = "" { didSet { index = 0 } }
    var index = 0
    var filtered: Bool { section != nil || filter != .all || !query.isEmpty }
}

// Both direct window closure and dismissal from the parent can bypass onDisappear.
private struct BackupComparisonWindow: NSViewRepresentable {
    let model: ConfigurationBackupComparisonModel

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        for name in [NSWindow.willCloseNotification, NSWindow.didEndSheetNotification] {
            NotificationCenter.default.addObserver(view, selector: #selector(Observer.changed(_:)), name: name, object: nil)
        }
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.model = model }

    final class Observer: NSView {
        weak var model: ConfigurationBackupComparisonModel?

        @objc func changed(_ notification: Notification) {
            guard let window, let sender = notification.object as? NSWindow else { return }
            // The open panel is a child of this window. Its dismissal must keep the report.
            if notification.name == NSWindow.didEndSheetNotification {
                if sender === window.sheetParent { model?.leave() }
                return
            }
            var current: NSWindow? = window
            while let ancestor = current {
                if ancestor === sender { model?.leave(); return }
                current = ancestor.sheetParent
            }
        }
    }
}
