import AppKit
import SwiftUI

struct DirectoryComparisonView: WorkspacePage {
    @Bindable var model: DirectoryComparisonModel
    @State private var panel: NSOpenPanel?
    @State private var selection: Data?
    @State private var detail: DirectoryComparison.Row?
    @State private var sizes: DirectorySizeReview?
    @State private var skippedRequest: SkippedRequest?
    @FocusState private var searching: Bool

    private struct SkippedRequest: Identifiable {
        let id = UUID()
        let review: DirectorySkippedReview
    }

    private var presenting: Bool { panel != nil || detail != nil || sizes != nil || skippedRequest != nil }
    private var hasFolders: Bool { DirectoryComparison.Side.allCases.contains { model.url($0) != nil } }

    var pageContent: some View {
        AppPage(.browser) {
            VStack(spacing: 0) {
                VStack(spacing: AppTokens.inlineGap) {
                    ForEach(DirectoryComparison.Side.allCases, id: \.self) { side in folder(side) }
                }
                .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
                .disabled(model.isRunning || presenting)
                Divider()
                if let report = model.report {
                    results(report).disabled(presenting)
                } else {
                    introduction
                }
            }
        }
        .appWindowToolbar(.directoryComparison, subtitle: "按相对路径对比，不读取文件内容") {
            if let report = model.report {
                AppCopyButton("复制摘要", text: { LocalReportArtifact.directoryComparison(report).plainText })
                    .labelStyle(.titleOnly)
                    .disabled(model.isRunning || presenting)
                    .help("复制不含路径、文件名和文件内容的聚合摘要")
            }
            Button("清空", systemImage: "xmark.circle", action: model.clear)
                .labelStyle(.titleOnly).disabled(!hasFolders || model.isRunning || presenting)
                .help("清空两个目录的选择和对比结果，保留磁盘上的文件")
            if model.isRunning {
                Button(model.isCancelling ? "正在取消" : "取消对比", systemImage: "stop.fill", action: model.cancel)
                    .appPrimaryToolbarAction().disabled(model.isCancelling)
            } else {
                Button(model.report == nil ? "开始对比" : "重新对比", systemImage: "arrow.left.arrow.right", action: model.start)
                    .appPrimaryToolbarAction().disabled(!model.canStart || presenting)
                    .help("只读检查两个本机文件夹，不修改文件")
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: presenting)
        .sheet(item: $detail) { row in
            DirectoryComparisonDetail(row: row, a: folderPath(.a), b: folderPath(.b))
        }
        .sheet(item: $sizes) { review in
            DirectorySizeReviewView(review: review) {
                if sizes?.id == review.id { sizes = nil }
            }
        }
        .sheet(item: $skippedRequest) { request in
            DirectorySkippedReviewView(review: request.review) {
                if skippedRequest?.id == request.id { skippedRequest = nil }
            }
        }
        .onChange(of: model.report?.skipped.id) {
            selection = model.page.rows.first?.id
            detail = nil
            sizes = nil
            skippedRequest = nil
        }
        .onDisappear {
            let pending = panel
            panel = nil
            pending?.cancel(nil)
            detail = nil
            sizes = nil
            skippedRequest = nil
            model.leave()
        }
    }

    private func folderPath(_ side: DirectoryComparison.Side) -> String {
        guard let url = model.url(side) else { return "尚未选择文件夹" }
        return DirectoryComparison.displayPath(Data(url.path.utf8))
    }

    private func folder(_ side: DirectoryComparison.Side) -> some View {
        let chosen = model.url(side) != nil
        let path = folderPath(side)
        let action = chosen ? "更换" : "选择"
        return HStack(spacing: AppTokens.rowGap) {
            Label(side.rawValue, systemImage: "folder").font(.headline).frame(width: 38, alignment: .leading)
            Text(verbatim: path).font(.callout.monospaced()).foregroundStyle(chosen ? .primary : .secondary)
                .lineLimit(1).truncationMode(.middle).help(path)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("\(action)…") { choose(side) }.buttonStyle(WorkspaceOutlineButtonStyle()).fixedSize()
                .accessibilityLabel("\(action)文件夹 \(side.rawValue)")
        }
    }

    private func choose(_ side: DirectoryComparison.Side) {
        guard !model.isRunning, !presenting, let window = NSApp.keyWindow, window.attachedSheet == nil else { return }
        let picker = NSOpenPanel()
        picker.title = "选择文件夹 \(side.rawValue)"
        picker.prompt = "选择"
        picker.canChooseFiles = false
        picker.canChooseDirectories = true
        picker.canCreateDirectories = false
        picker.allowsMultipleSelection = false
        picker.resolvesAliases = false
        picker.treatsFilePackagesAsDirectories = false
        panel = picker
        picker.beginSheetModal(for: window) { [weak picker] response in
            guard let picker, panel === picker else { return }
            panel = nil
            if response == .OK, let url = picker.url { model.setFolder(url, for: side) }
        }
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                if model.isRunning {
                    HStack(spacing: AppTokens.inlineGap) {
                        ProgressView().controlSize(.small)
                        Text(model.isCancelling ? "正在取消对比…" : "正在核对两个目录，已扫描 \(model.progress) 项")
                            .monospacedDigit()
                    }
                } else if let message = model.message {
                    AppBanner(message, severity: model.wasCancelled ? .info : .warning)
                }
                AppSection("对比范围") {
                    AppCard {
                        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                            Label("选择两个互不包含的本机文件夹。对比包含隐藏项，区分路径大小写。", systemImage: "folder")
                            Label("文件只核对大小和修改时间，目录只核对结构和类型。属性相同的文件内容仍可能不同。", systemImage: "doc.text")
                            Label("跳过应用和文档包、符号链接、特殊文件、其他挂载卷和未下载的占位项。", systemImage: "forward.end")
                            Label("每侧最多 2 万项、64 层，路径累计不超过 16 MiB。无法完整读取时不显示部分结果。", systemImage: "info.circle")
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(AppTokens.compactMargin).frame(maxWidth: AppTokens.formWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func summary(_ report: DirectoryComparison.Report) -> some View {
        let review = report.skipped
        let date = Text("快照 \(report.date.formatted(date: .abbreviated, time: .standard))")
            .foregroundStyle(.secondary)
        let counts = HStack(spacing: AppTokens.inlineGap) {
            Text("差异 \(report.count(.differences)) 项")
            Button("未比较 \(review.total) 项") { show(.skipped) }
                .buttonStyle(.link).disabled(review.total == 0)
                .help("按条目或整个子树计数。清除当前搜索并查看所有未比较项。")
            Button("按原因核对…") {
                guard !presenting, !model.isRunning, !model.isFiltering, review.total > 0,
                      model.report?.skipped.id == review.id else { return }
                skippedRequest = SkippedRequest(review: review)
            }
            .controlSize(.small).disabled(review.total == 0 || model.isRunning || model.isFiltering)
            .help("按侧别和原因查看完整快照中的未比较项，保留当前筛选和页码")
        }.fixedSize()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: AppTokens.inlineGap) {
                date.fixedSize()
                Spacer(minLength: 0)
                counts
            }
            VStack(alignment: .leading, spacing: 4) {
                date
                counts
            }.frame(maxWidth: .infinity, alignment: .leading)
        }.font(.callout).monospacedDigit()
    }

    private func results(_ report: DirectoryComparison.Report) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: AppTokens.inlineGap) {
                summary(report)
                HStack(spacing: AppTokens.inlineGap) {
                    LocalToolSearchField(prompt: "搜索相对路径", text: $model.query, findTitle: "搜索目录对比结果",
                                         onCancel: model.clearFilters, onSubmit: openSelected, onMove: moveSelection,
                                         literalInput: true)
                        .focused($searching).accessibilityHint("上下键选择当前页条目，回车查看详情")
                    Picker("对比分类", selection: Binding(get: { model.filter }, set: { filter in
                        if filter == .skipped { model.query = "" }
                        model.filter = filter
                    })) {
                        ForEach(DirectoryComparison.Filter.allCases, id: \.self) { filter in
                            Text("\(filter.rawValue)（\(report.count(filter))）").tag(filter)
                        }
                    }.pickerStyle(.menu).labelsHidden().fixedSize().help("各分类数量按完整快照计算")
                    Spacer(minLength: 0)
                    Button("清除筛选", action: model.clearFilters).buttonStyle(.link).fixedSize()
                        .disabled(model.query.isEmpty && model.filter == .differences)
                        .keyboardShortcut(searching ? nil : .cancelAction)
                        .help("清空搜索并恢复全部差异（Esc）")
                }
            }.padding(.vertical, AppTokens.rowGap).padding(.horizontal, AppTokens.compactMargin)
            Divider()
            Group {
                if model.isFiltering { ProgressView("正在筛选…") }
                else if model.page.rows.isEmpty { emptyResults(report) }
                else { list }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer(report.sizes)
        }
    }

    private func show(_ filter: DirectoryComparison.Filter) {
        model.query = ""
        model.filter = filter
    }

    private func emptyResults(_ report: DirectoryComparison.Report) -> some View {
        let skipped = report.count(.skipped)
        return VStack(spacing: AppTokens.inlineGap) {
            if report.count(.all) == 0 {
                Label("两个文件夹均为空", systemImage: "folder")
            } else if model.filter == .differences && report.count(.differences) == 0 {
                if report.count(.same) == 0 {
                    Label("没有可比较的条目", systemImage: "questionmark.folder")
                } else {
                    Label("已比较的条目未发现属性差异", systemImage: "equal.circle")
                    Text("未核对文件内容。查看全部可浏览目录和文件。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if skipped > 0 { Button("查看未比较项") { show(.skipped) } }
                else { Button("查看全部") { show(.all) } }
            } else {
                Label("没有匹配的条目", systemImage: "magnifyingglass")
                Button("查看全部") { show(.all) }
            }
        }.padding(AppTokens.inlineGap)
    }

    private var list: some View {
        ScrollViewReader { proxy in
            List(model.page.rows, selection: $selection) { row in
                DirectoryComparisonRow(row: row).tag(row.id).id(row.id)
                    .onTapGesture(count: 2) { selection = row.id; openSelected() }
            }
            .listStyle(.inset).accessibilityLabel("目录对比结果")
            .onKeyPress(.return) { openSelected(); return .handled }
            .onChange(of: model.page.rows.first?.id, initial: true) { _, id in selection = id }
            .onChange(of: selection) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    private var selected: DirectoryComparison.Row? {
        model.page.rows.first { $0.id == selection }
    }

    private func moveSelection(_ offset: Int) -> Bool {
        let rows = model.page.rows
        guard !rows.isEmpty, !presenting else { return false }
        let current = rows.firstIndex { $0.id == selection } ?? 0
        selection = rows[min(max(0, current + offset), rows.count - 1)].id
        return true
    }

    private func openSelected() {
        guard !presenting, let selected else { return }
        detail = selected
    }

    private func footer(_ review: DirectorySizeReview) -> some View {
        let page = model.page
        let controls = HStack(spacing: AppTokens.inlineGap) {
            if !model.isFiltering {
                Text("匹配 \(page.count) 项").foregroundStyle(.secondary).fixedSize()
            }
            Spacer(minLength: 0)
            if page.pages > 1 {
                Button("上一页", systemImage: "chevron.left") { model.movePage(-1) }
                    .keyboardShortcut(.pageUp, modifiers: .command)
                    .disabled(page.index == 0).help("上一页（⌘Page Up）")
                Text("\(page.index + 1)/\(page.pages) 页").fixedSize()
                Button("下一页", systemImage: "chevron.right") { model.movePage(1) }
                    .keyboardShortcut(.pageDown, modifiers: .command)
                    .disabled(page.index + 1 >= page.pages).help("下一页（⌘Page Down）")
            }
            Button("容量变化…") {
                guard !presenting, !model.isRunning, !model.isFiltering, model.report?.sizes.id == review.id else { return }
                sizes = review
            }
            .fixedSize().disabled(model.isRunning || model.isFiltering)
            .help("查看完整快照中普通文件的大小变化，保留当前筛选和页码")
            Button("查看详情", action: openSelected).fixedSize().disabled(selected == nil)
                .help("查看完整相对路径和两侧属性（回车）")
        }
        return ViewThatFits(in: .horizontal) {
            controls.labelStyle(.titleOnly)
            controls.labelStyle(.iconOnly).controlSize(.small)
        }
        .monospacedDigit().padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
    }
}

enum DirectoryComparisonLabels {
    private static let secondsFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    static func description(_ item: DirectoryComparison.Item?) -> String {
        switch item {
        case nil: return "无此项"
        case .directory: return "目录"
        case .skipped(let reason): return "未比较 · \(reason)"
        case let .file(bytes, seconds, nanoseconds):
            // Keep the original fraction outside Date to preserve one-nanosecond differences.
            guard (-62_135_596_800...253_402_300_799).contains(seconds) else {
                return "\(bytes) 字节 · Unix 时间 \(seconds) 秒 + \(nanoseconds) 纳秒"
            }
            let date = secondsFormatter.string(from: Date(timeIntervalSince1970: TimeInterval(seconds)))
            let fraction = String(format: "%09d", nanoseconds)
            return "\(bytes) 字节 · \(date).\(fraction) UTC"
        }
    }
}

private struct DirectoryComparisonRow: View {
    let row: DirectoryComparison.Row

    var body: some View {
        let a = DirectoryComparisonLabels.description(row.a)
        let b = DirectoryComparisonLabels.description(row.b)
        let summary = "\(row.path) · \(row.title)\nA  \(a)\nB  \(b)"
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(verbatim: row.path).font(.headline).truncationMode(.middle)
                Spacer(minLength: AppTokens.inlineGap)
                AppStatusBadge(row.title, severity: row.kind == .skipped ? .warning : row.kind == .same ? .neutral : .info).fixedSize()
            }
            Group {
                Text(verbatim: "A  \(a)")
                Text(verbatim: "B  \(b)")
            }.font(.callout).monospacedDigit().foregroundStyle(.secondary)
        }
        .lineLimit(1).padding(.vertical, 4).contentShape(Rectangle())
        .help(summary).accessibilityElement(children: .ignore).accessibilityLabel(summary)
        .accessibilityHint("回车查看完整路径和属性")
    }
}

struct DirectoryComparisonDetail: View {
    let row: DirectoryComparison.Row
    let a: String?
    let b: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        AppEditorSheet("对比详情", subtitle: row.title, width: 510, tool: .directoryComparison) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                    section("相对路径", path: row.path)
                    section("文件夹 A", path: a, info: DirectoryComparisonLabels.description(row.a))
                    section("文件夹 B", path: b, info: DirectoryComparisonLabels.description(row.b))
                    Text(row.kind == .skipped ? "未比较的目录按整个子树计为一项，不再列出两侧的下级条目。" : "文件只比较大小和修改时间。目录只比较结构和类型。未读取文件内容。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding([.horizontal, .bottom], AppTokens.compactMargin)
                .textSelection(.enabled)
            }.frame(height: 264)
        } footer: {
            Button("完成", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        }
    }

    private func section(_ title: String, path: String?, info: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let path { Text(verbatim: path).font(.callout.monospaced()).foregroundStyle(.secondary) }
            if let info { Text(verbatim: info).monospacedDigit() }
        }
    }
}
