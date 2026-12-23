import AppKit
import SwiftUI

struct ToolboxTimeIntervalsView: View {
    private typealias Intervals = ToolboxTimeIntervals
    private enum Filter: String, CaseIterable {
        case all = "全部", reverse = "倒序", duplicate = "重复"
    }

    private struct PageID: Hashable {
        let report: UUID
        let filter: Filter
        let index: Int
    }

    /// Differences and first occurrences always refer to the original sequence.
    private struct Page {
        let id: PageID
        let counts: [Filter: Int]
        let pages: Int
        let rows: [Intervals.Row]

        init(_ report: Intervals.Report, filter: Filter, index: Int) {
            let size = 100
            let reverse = report.rows.filter { ($0.previous ?? 0) < 0 }
            let duplicate = report.rows.filter { $0.firstOccurrence != nil }
            let matches = switch filter {
            case .all: report.rows
            case .reverse: reverse
            case .duplicate: duplicate
            }
            counts = [.all: report.rows.count, .reverse: reverse.count, .duplicate: duplicate.count]
            pages = (matches.count + size - 1) / size
            let current = min(index, max(0, pages - 1))
            id = PageID(report: report.id, filter: filter, index: current)
            rows = Array(matches.dropFirst(current * size).prefix(size))
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var session: ToolboxTimeIntervalsSession
    @State private var filter: Filter = .all
    @State private var page = 0
    @State private var selection: Int?
    @State private var closing = false

    init(session: ToolboxTimeIntervalsSession? = nil) {
        _session = State(initialValue: session ?? ToolboxTimeIntervalsSession())
    }

    var body: some View {
        let result = session.report.map { Page($0, filter: filter, index: page) }
        AppEditorSheet("时间间隔核对", subtitle: subtitle, width: AppTokens.sheetWide, tool: .toolbox) {
            Group {
                if closing {
                    Color.clear
                } else if session.isAnalyzing {
                    ProgressView("正在本机核对时间点…").frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let result {
                    results(result)
                } else {
                    editor
                }
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(height: 325, alignment: .top)
        } footer: {
            if !closing { actions(result) }
        }
        .privacySensitive()
        .searchSheetEscape(perform: escape)
        .onDisappear { session.leave() }
    }

    private var subtitle: String {
        guard let report = session.report else { return "每行一个时间点，至少两条。按输入顺序在本机核对。" }
        return "\(session.format.rawValue) · 共 \(report.rows.count) 个时间点 · 忽略空行 \(report.ignoredLines) · 统一显示 UTC"
    }

    private var example: String {
        switch session.format {
        case .seconds: "1710000000\n1710000001.250\n1710000000.900"
        case .milliseconds: "1710000000000\n1710000001250\n1710000000900"
        case .iso8601: "2024-03-09T16:00:00Z\n2024-03-10T00:00:01.250+08:00\n2024-03-09T16:00:00.900Z"
        }
    }

    private var editor: some View {
        @Bindable var session = session
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Picker("时间格式", selection: $session.format) {
                ForEach(Intervals.Format.allCases, id: \.self) { format in
                    Text(format.rawValue).tag(format)
                }
            }.pickerStyle(.segmented)
            if let error = session.error { AppBanner(error, severity: .error) }
            Text("时间点列表").font(.callout.weight(.medium))
            ZStack(alignment: .topLeading) {
                ToolboxTextEditor(text: session.inputBinding, label: "时间点列表")
                    .id(session.editorID).padding(AppTokens.inlineGap)
                if session.input.isEmpty {
                    Text(verbatim: example).font(.callout.monospaced()).foregroundStyle(.tertiary)
                        .padding(.horizontal, 9).padding(.vertical, 10)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }.appSurface()
            Text("最多 2,000 行、256 KiB。空行和只有空格或 Tab 的行会忽略，保留原行号。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func results(_ result: Page) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Picker("筛选", selection: Binding(get: { filter }, set: { value in
                if value != filter { filter = value; changePage(0) }
            })) {
                ForEach(Filter.allCases, id: \.self) { item in
                    Text(verbatim: "\(item.rawValue)（\(result.counts[item, default: 0])）").tag(item)
                }
            }.pickerStyle(.segmented).labelsHidden()
            if result.rows.isEmpty {
                ContentUnavailableView("没有符合条件的时间点", systemImage: "line.3.horizontal.decrease.circle")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(result.rows, selection: $selection) { row in
                    intervalRow(row).tag(row.id).contentShape(Rectangle())
                }
                .listStyle(.inset).appSurface().id(result.id)
                .accessibilityLabel("时间间隔列表")
                .task(id: result.id) {
                    guard !Task.isCancelled else { return }
                    selection = result.rows.first?.id
                }
            }
            Text("倒序表示早于上一条，重复表示此前出现过同一时间点。两者可同时出现，筛选后仍按原顺序计算间隔。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func intervalRow(_ row: Intervals.Row) -> some View {
        let reverse = (row.previous ?? 0) < 0
        let previous = row.previous.map { "\($0) 毫秒" } ?? "—"
        let first = "\(row.fromFirst) 毫秒"
        let status = (reverse ? "，倒序" : "") + (row.firstOccurrence.map { "，重复，首见于第 \($0) 行" } ?? "")
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: AppTokens.inlineGap) {
                Text(verbatim: "第 \(row.id) 行").fontWeight(.medium).frame(width: 72, alignment: .leading)
                Text(verbatim: row.utc).font(.callout.monospaced())
                Spacer(minLength: 0)
                if reverse { Label("倒序", systemImage: "arrow.down").font(.caption.weight(.medium)) }
                if let line = row.firstOccurrence {
                    Text(verbatim: "重复 · 首见第 \(line) 行").font(.caption.weight(.medium))
                }
            }
            HStack(spacing: AppTokens.rowGap) {
                Text(verbatim: "距上条 \(previous)").frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: "距首条 \(first)").frame(maxWidth: .infinity, alignment: .leading)
            }.foregroundStyle(.secondary)
        }
        .font(.callout.monospacedDigit()).frame(minHeight: AppTokens.minRowHeight, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: "第 \(row.id) 行，UTC \(row.utc)，距上条 \(previous)，距首条 \(first)\(status)"))
    }

    @ViewBuilder private func actions(_ result: Page?) -> some View {
        if session.isAnalyzing {
            Button("取消核对", action: session.cancel)
        } else if let result {
            Button("返回编辑", systemImage: "chevron.backward", action: session.edit)
            if result.pages > 1 {
                Button("上一页") { if page > 0 { changePage(page - 1) } }
                    .disabled(result.id.index == 0).keyboardShortcut(.pageUp, modifiers: .command)
                Text("\(result.id.index + 1)/\(result.pages) 页").font(.callout.monospacedDigit())
                Button("下一页") { if page + 1 < result.pages { changePage(page + 1) } }
                    .disabled(result.id.index + 1 >= result.pages).keyboardShortcut(.pageDown, modifiers: .command)
            }
        } else {
            Button("清空", action: session.reset)
                .disabled(session.input.isEmpty && session.error == nil && session.format == .seconds)
        }
        Spacer(minLength: 0)
        Button("关闭", action: close)
        if result == nil && !session.isAnalyzing {
            Button("核对间隔", systemImage: "clock.arrow.2.circlepath") {
                guard !composing else { return }
                filter = .all
                changePage(0)
                session.analyze()
            }
            .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            .disabled(!session.canAnalyze).help("核对间隔（⌘Return）")
        }
    }

    private func changePage(_ number: Int) {
        page = number
        selection = nil
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private func escape() {
        guard !composing else { return }
        if session.isAnalyzing { session.cancel() }
        else if session.report != nil { session.edit() }
        else { close() }
    }

    private func close() {
        guard !closing else { return }
        closing = true
        session.leave()
        dismiss()
    }
}
