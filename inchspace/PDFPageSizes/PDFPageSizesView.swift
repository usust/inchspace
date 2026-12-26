import AppKit
import SwiftUI

struct PDFPageSizesView: WorkspacePage {
    @State private var model: PDFPageSizesModel
    @Environment(\.isEnabled) private var enabled

    init(model: PDFPageSizesModel? = nil) {
        _model = State(initialValue: model ?? PDFPageSizesModel())
    }

    var pageContent: some View {
        AppPage(.browser) {
            if model.isBusy {
                ProgressView("正在本机检查 PDF 页面尺寸…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = model.report {
                PDFPageSizeResults(report: report).id(report.id).disabled(model.isChoosing)
            } else {
                introduction
            }
        }
        .appWindowToolbar(.pdfPageSizes, subtitle: "只读检查纸型、方向和裁切范围") {
            if let report = model.report {
                AppCopyButton("复制摘要", text: { LocalReportArtifact.pdfPageSizes(report).plainText })
                    .labelStyle(.titleOnly)
                    .disabled(model.isBusy || model.isChoosing)
                    .help("复制不含正文、文件名和路径的页面尺寸摘要")
            }
            Button(model.isBusy ? "取消检查" : "清空", systemImage: "xmark.circle", action: model.clear)
                .labelStyle(.titleOnly)
                .disabled(model.isChoosing || (!model.isBusy && model.report == nil && model.errorMessage == nil))
                .help(model.isBusy ? "停止本次检查" : "清空检查结果，保留原文件")
            Button("选择 PDF…", systemImage: "doc", action: model.choosePDF)
                .appPrimaryToolbarAction().disabled(model.isBusy || model.isChoosing)
                .help("选择一份本机 PDF（⌘N）")
        }
        .appCommands {
            if enabled && !model.isBusy && !model.isChoosing {
                AppCommand("选择 PDF…", key: "n", action: model.choosePDF)
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: model.isChoosing)
        .background { LocalFileWindow { [weak model] in model?.leave() }.allowsHitTesting(false) }
        .onDisappear { model.leave() }
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                if let error = model.errorMessage { AppBanner(error, severity: .error) }
                AppSection("打印或合并前检查页面尺寸") {
                    AppCard {
                        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                            Label("选择一份本机未加密的 PDF，文件不超过 64 MiB，最多 2,000 页。", systemImage: "doc")
                            Label("按旋转后的可见尺寸区分规格，查找不同尺寸、方向或经过裁切的页面。", systemImage: "ruler")
                            Label("仅查看页面规格，不提取正文、不上传或修改文件。离开本页会清空结果。", systemImage: "lock")
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(AppTokens.compactMargin).frame(maxWidth: AppTokens.formWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

struct PDFPageSizesSelection {
    typealias Report = PDFPageSizeReport
    enum Filter: String, CaseIterable {
        case all = "全部页面", other = "非主规格", cropped = "已裁切", unknown = "无法判定"
        case portrait = "纵向", landscape = "横向", square = "正方形"

        func pages(in report: Report) -> [Report.Page] {
            if self == .all { return report.pages }
            return report.pages.filter { page in
                switch self {
                case .all: true
                case .other: report.mainSize != nil && page.size != nil && page.size != report.mainSize
                case .cropped: page.isCropped
                case .unknown: page.size == nil
                case .portrait: page.size?.orientation == .portrait
                case .landscape: page.size?.orientation == .landscape
                case .square: page.size?.orientation == .square
                }
            }
        }
    }

    private(set) var filter: Filter = .all
    var selected: Int?
    var input = "" { didSet { invalid = false } }
    private(set) var invalid = false
    private(set) var locationRequest = 0

    init(report: Report) { selected = report.pages.first?.number }

    mutating func show(_ filter: Filter, in report: Report) {
        self.filter = filter
        selected = filter.pages(in: report).first?.number
        input = ""
    }

    mutating func locate(in report: Report) -> Bool {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.allSatisfy({ (48...57).contains($0) }), let page = Int(text),
              report.pages.contains(where: { $0.number == page }) else {
            invalid = true
            return false
        }
        filter = .all
        selected = page
        input = ""
        // Repeating a jump should also reveal a selection scrolled out of view.
        locationRequest += 1
        return true
    }

    static func mainDescription(_ report: Report) -> String {
        guard let size = report.mainSize else {
            return report.groups.isEmpty ? "所有页面均无法判定尺寸" : "最多页数的规格并列，未指定主规格"
        }
        return "主规格 · \(size.label) · \(size.orientation.rawValue)"
    }

    static func rowDescription(_ page: Report.Page) -> String {
        let title = "第 \(page.number) 页"
        guard let size = page.size else { return "\(title)，无法判定尺寸" }
        let paper = size.paper.map { "纸型约为 \($0)" } ?? "其他纸型"
        return "\(title)，可见尺寸 \(size.label)，\(paper)，\(size.orientation.rawValue)，\(page.isCropped ? "已裁切" : "未裁切")"
    }
}

private struct PDFPageSizeResults: View {
    typealias Report = PDFPageSizeReport
    typealias Filter = PDFPageSizesSelection.Filter
    let report: Report
    @State private var selection: PDFPageSizesSelection

    init(report: Report) {
        self.report = report
        _selection = State(initialValue: PDFPageSizesSelection(report: report))
    }

    var body: some View {
        let rows = selection.filter.pages(in: report)
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Text("共 \(report.pages.count) 页 · \(report.groups.count) 种规格 · 已裁切 \(report.croppedCount) 页 · 无法判定 \(report.unknownCount) 页")
                .font(.headline).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            Text(PDFPageSizesSelection.mainDescription(report)).font(.callout).foregroundStyle(.secondary)
                .help("按旋转后的可见宽高分组，保留一位小数。页数最多的为主规格，并列或无法判定时不指定。")
            controls
            PDFPageTable(rows: rows, selection: $selection)
                .accessibilityHidden(rows.isEmpty)
                .overlay {
                    if rows.isEmpty {
                        VStack(spacing: AppTokens.inlineGap) {
                            Text("没有符合条件的页面").foregroundStyle(.secondary)
                            Button("查看全部") { selection.show(.all, in: report) }
                        }
                    }
                }
                .clipShape(.rect(cornerRadius: AppTokens.radiusCard)).appSurface()
            if let page = rows.first(where: { $0.number == selection.selected }) { detail(page) }
            Text("按旋转后的可见宽高分组，精确到 0.1 毫米。纸型为近似参考，宽高各允许相差 1 毫米。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
        .frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
        .privacySensitive()
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: AppTokens.inlineGap) {
                Picker("页面筛选", selection: Binding(get: { selection.filter }, set: { selection.show($0, in: report) })) {
                    ForEach(Filter.allCases, id: \.self) { filter in
                        if filter != .other || report.mainSize != nil {
                            Text("\(filter.rawValue)（\(filter.pages(in: report).count)）").tag(filter)
                        }
                    }
                }.pickerStyle(.menu).labelsHidden().fixedSize().help("按完整文档筛选页面")
                Spacer(minLength: 0)
                LocalToolSearchField(prompt: "页码 1–\(report.pages.count)", text: $selection.input,
                                     findTitle: "定位 PDF 页码", onCancel: { selection.input = "" }, onSubmit: locate, literalInput: true)
                    .frame(maxWidth: 170)
                    .accessibilityHint("输入原始页码并按回车。定位会恢复显示全部页面。")
                Button(selection.filter == .all ? "定位" : "在全部中定位", action: locate)
                    .fixedSize().disabled(selection.input.isEmpty)
                    .help("按原始页码定位，并恢复显示全部页面")
            }
            Text(selection.invalid ? "请输入 1 至 \(report.pages.count) 的整数页码。" : "按原始页码定位，定位后显示全部页面。")
                .font(.caption).foregroundStyle(selection.invalid ? Color.red : .secondary)
        }
    }

    private func locate() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        _ = selection.locate(in: report)
    }

    private func detail(_ page: Report.Page) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: AppTokens.inlineGap) {
                Text("第 \(String(page.number)) 页").font(.headline)
                if let size = page.size, let rotation = page.rotation {
                    Text("旋转 \(rotation)°")
                    if page.isCropped {
                        Label("已裁切", systemImage: "crop").help("可见范围小于整页。细微裁切后，四舍五入的尺寸可能相同。")
                    }
                    Spacer(minLength: 0)
                    if let count = report.groups.first(where: { $0.size == size })?.pageNumbers.count {
                        Text("同规格 \(count) 页").foregroundStyle(.secondary)
                    }
                }
            }
            if let media = page.mediaSize, let visible = page.size {
                Text("整页（MediaBox） \(media.label)")
                Text("可见（裁切框与整页交集）  \(visible.label)")
            } else {
                Text("无法判定此页尺寸，不计入主规格和方向统计。")
            }
        }
        .font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct PDFPageSizeCell: View {
    let page: PDFPageSizeReport.Page

    var body: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Text("第 \(String(page.number)) 页").frame(width: 72, alignment: .leading)
            if let size = page.size {
                Text(size.label).lineLimit(1).help(size.label)
                Spacer(minLength: 0)
                if page.isCropped { Image(systemName: "crop").help("可见范围小于整页") }
                Text(size.paper.map { "约 \($0)" } ?? "其他").foregroundStyle(.secondary).fixedSize()
                Text(size.orientation.rawValue).fixedSize()
            } else {
                Label("无法判定尺寸", systemImage: "questionmark.circle")
                Spacer(minLength: 0)
            }
        }
        .monospacedDigit().frame(minHeight: 32).contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(PDFPageSizesSelection.rowDescription(page))
    }
}

// Keep the selected row and viewport in sync when jumping across thousands of
// pages. Updating a large SwiftUI List can reenter its NSTableView delegate.
private struct PDFPageTable: NSViewRepresentable {
    typealias Page = PDFPageSizeReport.Page
    let rows: [Page]
    @Binding var selection: PDFPageSizesSelection

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = NSTableView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        let column = NSTableColumn(identifier: .init("page"))
        column.title = "页码、可见尺寸和纸型"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        table.rowHeight = 36
        table.allowsEmptySelection = false
        table.setAccessibilityLabel("PDF 各页尺寸")
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? NSTableView else { return }
        let coordinator = context.coordinator
        table.isEnabled = context.environment.isEnabled && !rows.isEmpty
        coordinator.selection = $selection
        let changed = coordinator.filter != selection.filter
        let jump = coordinator.request != selection.locationRequest
        guard changed || jump else { return }
        coordinator.filter = selection.filter
        coordinator.request = selection.locationRequest
        coordinator.updating = true
        defer { coordinator.updating = false }
        if changed {
            coordinator.rows = rows
            table.reloadData()
        }
        guard let index = rows.firstIndex(where: { $0.number == selection.selected }) else { return }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
        if jump {
            let request = coordinator.request
            if table.window?.makeFirstResponder(table) != true {
                DispatchQueue.main.async { [weak table, weak coordinator] in
                    guard let table, let coordinator, coordinator.request == request,
                          table.selectedRow == index, table.window != nil,
                          table.window?.attachedSheet == nil else { return }
                    table.window?.makeFirstResponder(table)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var selection: Binding<PDFPageSizesSelection>?
        var filter: PDFPageSizesSelection.Filter?
        var request = 0
        var rows: [Page] = []
        var updating = false

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard rows.indices.contains(row), let id = tableColumn?.identifier else { return nil }
            let content = PDFPageSizeCell(page: rows[row])
            if let view = tableView.makeView(withIdentifier: id, owner: nil) as? NSHostingView<PDFPageSizeCell> {
                view.rootView = content
                return view
            }
            let view = NSHostingView(rootView: content)
            view.identifier = id
            view.sizingOptions = []
            return view
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating, let table = notification.object as? NSTableView,
                  rows.indices.contains(table.selectedRow) else { return }
            selection?.wrappedValue.selected = rows[table.selectedRow].number
        }
    }
}
