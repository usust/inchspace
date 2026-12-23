import AppKit
import SwiftUI

struct EnvironmentReferencesView: View {
    let lookup: EnvironmentReferenceLookup
    let isCurrent: Bool
    let close: () -> Void
    var width: CGFloat = AppTokens.sheetWide
    @State private var report: EnvironmentReferences.Report?
    @State private var showDependents = true
    @State private var search = ""
    @State private var selected: String?

    var body: some View {
        AppEditorSheet("查看引用关系", subtitle: "所有已读取的配置文件 · 仅显示变量名", width: width, tool: .environmentVariables) {
            Group {
                if !isCurrent {
                    ContentUnavailableView("配置或选择已变化", systemImage: "arrow.clockwise",
                                           description: Text("请关闭并重新打开引用关系。"))
                } else if lookup.snapshot.tooLarge {
                    ContentUnavailableView("引用关系超出显示范围", systemImage: "exclamationmark.triangle",
                                           description: Text("最多 2 万个声明名、10 万条引用，单个名称限 4096 字节，名称与引用共限 8 MiB。"))
                } else if let report {
                    results(report)
                } else {
                    ProgressView("正在整理引用关系…")
                }
            }
            .frame(maxWidth: .infinity).frame(height: 260)
            .padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.rowGap)
        } footer: {
            if isCurrent, !lookup.snapshot.tooLarge {
                Text("静态引用包含停用和被覆盖的声明，不含草稿，不能据此判断实际生效情况。")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button("关闭", action: close)
                .keyboardShortcut(!isCurrent || report == nil ? .cancelAction : nil)
        }
        .task(id: isCurrent) {
            guard isCurrent, !lookup.snapshot.tooLarge else { report = nil; return }
            let result = try? await lookup.snapshot.analyze(lookup.name)
            guard !Task.isCancelled else { return }
            report = result
        }
        .onExitCommand(perform: cancel)
    }

    private func cancel() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if isCurrent, !search.isEmpty { search = "" } else { close() }
    }

    private func results(_ report: EnvironmentReferences.Report) -> some View {
        let direction = showDependents ? report.dependents : report.dependencies
        let rows = search.isEmpty ? direction.rows : direction.rows.filter { $0.id.localizedCaseInsensitiveContains(search) }
        let active = rows.first { $0.id == selected } ?? rows.first
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text(verbatim: lookup.name).font(.body.monospaced().weight(.semibold)).lineLimit(1)
                    .truncationMode(.middle).help(lookup.name).frame(maxWidth: .infinity, alignment: .leading)
                Picker("引用方向", selection: $showDependents) {
                    Text("引用它的变量 \(report.dependents.rows.count)").tag(true)
                    Text("它引用的变量 \(report.dependencies.rows.count)").tag(false)
                }.pickerStyle(.segmented).labelsHidden().fixedSize().monospacedDigit()
            }
            HStack(spacing: AppTokens.inlineGap) {
                LocalToolSearchField(prompt: "搜索变量名", text: $search, focusRequest: 1, findTitle: "搜索变量名",
                                     onCancel: cancel, onMove: { step in
                    guard let index = rows.firstIndex(where: { $0.id == active?.id }) else { return false }
                    selected = rows[max(0, min(index + step, rows.count - 1))].id
                    return true
                }, literalInput: true)
                Spacer(minLength: 0)
                if direction.hasCycle {
                    AppStatusBadge("含循环", severity: .warning)
                        .help("这一方向的静态引用中存在环路。起点自身不计入变量数。")
                }
                Group {
                    if search.isEmpty {
                        Text("直接 \(direction.directCount) · 间接 \(direction.rows.count - direction.directCount)")
                    } else { Text("匹配 \(rows.count) / \(direction.rows.count)") }
                }.fixedSize()
            }.font(.callout).monospacedDigit().lineLimit(1)
            if lookup.snapshot.incomplete {
                Label("部分配置文件读取失败，引用关系可能不完整。", systemImage: "exclamationmark.triangle")
                    .font(.caption)
            }
            HStack(spacing: 0) {
                if let active, let chain = direction.chain(to: active.id) {
                    nameList(rows, active: active)
                    Divider()
                    detail(chain, depth: active.depth).id(active.id).id(showDependents)
                } else {
                    VStack(spacing: AppTokens.inlineGap) {
                        if !search.isEmpty {
                            Text("没有匹配的变量名")
                            Button("清除搜索") { search = "" }
                        } else if direction.hasCycle {
                            Text("仅发现自身引用")
                        } else {
                            Text(showDependents ? "没有发现其他变量引用它" : "没有发现它引用其他变量")
                        }
                    }.foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.appSurface()
        }
        .onChange(of: showDependents) { selected = nil }
    }

    private func nameList(_ rows: [EnvironmentReferences.Row], active: EnvironmentReferences.Row) -> some View {
        ScrollViewReader { proxy in
            List(rows, selection: Binding(get: { active.id as String? }, set: { selected = $0 })) { row in
                HStack {
                    Text(verbatim: row.id).font(.callout.monospaced()).truncationMode(.middle).help(row.id)
                    Spacer(minLength: 0)
                    Text(row.depth == 1 ? "直接" : "\(row.depth) 层")
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit().fixedSize()
                }.lineLimit(1).tag(row.id).accessibilityElement(children: .combine)
            }
            .id(search).id(showDependents).listStyle(.inset).accessibilityLabel("引用变量，按最短层数和名称排列")
            .task(id: active.id) {
                await Task.yield()
                if !Task.isCancelled { proxy.scrollTo(active.id) }
            }
        }.frame(width: width * 0.45)
    }

    private func detail(_ chain: EnvironmentReferences.Direction.Chain, depth: Int) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                Text("最短引用链 · \(depth) 层").font(.callout.weight(.medium))
                if chain.usesAutomaticPath { Text("包含自动加入 PATH 的引用").font(.caption).foregroundStyle(.secondary) }
                ForEach(chain.names.indices, id: \.self) { index in
                    if index == 4, chain.omitted > 0 {
                        Text("… 省略 \(chain.omitted) 个变量 …").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        if index != 0 { Text("引用").font(.caption).foregroundStyle(.secondary).fixedSize() }
                        Text(verbatim: chain.names[index]).font(.callout.monospaced()).lineLimit(1)
                            .truncationMode(.middle).help(chain.names[index])
                    }.accessibilityElement(children: .combine)
                }
            }.padding(AppTokens.rowGap).frame(maxWidth: .infinity, alignment: .leading)
        }.frame(maxWidth: .infinity)
    }
}
