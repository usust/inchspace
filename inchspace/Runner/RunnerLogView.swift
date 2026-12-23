import SwiftUI

struct RunnerLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: RunnerStore
    let task: RunnerTask
    @State private var search = ""
    @State private var errorsOnly = false
    @State private var showContext = false
    @State private var navigation = RunnerLogNavigation()
    @State private var confirmsClear = false
    @State private var showingHistory = false
    private var dialogPresented: Bool { showingHistory || confirmsClear }
    private let errorHelp = "含标准错误输出（stderr）及启动和退出异常提示。有错误输出不代表任务失败。"

    var body: some View {
        let snapshot = store.snapshots[task.id] ?? RunnerTaskSnapshot(id: task.id)
        let results = RunnerLogResults(logs: snapshot.logs, search: search, errorsOnly: errorsOnly, context: showContext)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                VStack(spacing: 0) {
                    header(results, proxy: proxy)
                    Divider()
                    searchControls(results, proxy: proxy)
                    Divider()
                    logList(results, proxy: proxy)
                }
            }
            HStack {
                AppStatusBadge(snapshot.state.title, severity: snapshot.state.severity, symbol: snapshot.state.symbol)
                if let code = snapshot.lastExitCode { Text("最近退出代码 \(code)") }
                Button("运行历史", systemImage: "clock.arrow.circlepath") { showingHistory = true }.buttonStyle(.link)
                Spacer()
                if snapshot.omittedLogCount > 0 { Text("已省略 \(snapshot.omittedLogCount) 条更早的日志") }
                Text(results.countText).monospacedDigit()
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 20).frame(height: 34)
        }
        .frame(minWidth: 690, minHeight: 460)
        .disabled(dialogPresented)
        .sheet(isPresented: $showingHistory) { RunnerHistoryView(store: store, taskID: task.id) }
        .confirmationDialog("清空“\(task.name)”的全部实时日志？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清空实时日志", role: .destructive) { store.clearLogs(task.id) }
            Button("取消", role: .cancel) {}
        } message: { Text(results.clearMessage) }
    }

    private func header(_ results: RunnerLogResults, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            WorkspaceTaskIcon(task: task, size: 32)
            AppFeatureTitle(task.name, subtitle: "运行日志").help(task.name)
            Spacer(minLength: 0)
            LocalToolSearchField(prompt: "搜索日志", text: $search, findTitle: "搜索日志",
                                 onCancel: { if results.filtered { clearFilters() } else { dismiss() } },
                                 onSubmit: {
                                     guard !dialogPresented else { return }
                                     reveal(navigation.move(by: 0, in: results), proxy: proxy)
                                 },
                                 literalInput: true)
                .frame(minWidth: 136, idealWidth: 188, maxWidth: 210)
            Toggle("自动滚动", isOn: $navigation.autoScroll).toggleStyle(.switch).controlSize(.small)
                .help("向上查看或定位匹配时暂停，回到底部后继续跟随")
            Button("清空实时日志…") { confirmsClear = true }.disabled(results.total == 0)
            Button("完成") { dismiss() }.keyboardShortcut(results.filtered ? nil : .cancelAction)
        }.padding(AppTokens.compactMargin)
    }

    private func clearFilters() {
        search = ""
        errorsOnly = false
        showContext = false
    }

    private func searchControls(_ results: RunnerLogResults, proxy: ScrollViewProxy) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            Toggle("错误输出", isOn: $errorsOnly).toggleStyle(.checkbox).fixedSize()
                .help(errorHelp).accessibilityHint(errorHelp)
            if results.filtered {
                matchControls(results, proxy: proxy)
            } else {
                Text(errorHelp).font(.callout).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
        }.frame(minHeight: 24)
            .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.inlineGap)
    }

    @ViewBuilder private func matchControls(_ results: RunnerLogResults, proxy: ScrollViewProxy) -> some View {
        let index = navigation.index(in: results)
        let count = results.matches.count
        Picker("日志显示方式", selection: $showContext) {
            Text("仅匹配").tag(false)
            Text("显示上下文").tag(true)
        }.labelsHidden().pickerStyle(.segmented).fixedSize().disabled(count == 0)
            .help("显示上下文时保留全部日志，并定位到当前匹配行")
        Spacer(minLength: 0)
        if navigation.showResume {
            Button("恢复跟随") { reveal(navigation.latest(in: results), proxy: proxy) }.buttonStyle(.link)
        }
        if let index {
            Button("第 \(index + 1) / \(count) 条", systemImage: "scope") {
                reveal(navigation.move(by: 0, in: results), proxy: proxy)
            }.buttonStyle(.link).monospacedDigit().help("定位到当前匹配行")
                .accessibilityLabel("定位到第 \(index + 1) 条匹配日志，共 \(count) 条")
        } else { Text("匹配 0 条").foregroundStyle(.secondary) }
        ControlGroup {
            Button("上一条", systemImage: "chevron.up") { reveal(navigation.move(by: -1, in: results), proxy: proxy) }
                .disabled((index ?? 0) == 0).help("上一条匹配日志（⇧⌘G）")
            Button("下一条", systemImage: "chevron.down") { reveal(navigation.move(by: 1, in: results), proxy: proxy) }
                .disabled((index ?? 0) + 1 >= count).help("下一条匹配日志（⌘G）")
        }.labelStyle(.iconOnly)
            .background {
                FindNavigationShortcuts(enabled: !dialogPresented && count > 1) { offset in
                    guard let target = navigation.move(by: offset, in: results) else { return false }
                    reveal(target, proxy: proxy)
                    return true
                }
            }
        Button("清除筛选", action: clearFilters).keyboardShortcut(.cancelAction)
    }

    private func logList(_ results: RunnerLogResults, proxy: ScrollViewProxy) -> some View {
        let current = navigation.index(in: results).map { results.matches[$0].id }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if results.entries.isEmpty {
                    Text(results.emptyMessage)
                        .foregroundStyle(.secondary).padding(24)
                }
                ForEach(results.entries) { entry in row(entry, current: entry.id == current).id(entry.id) }
            }
        }
        .background(Color(nsColor: .textBackgroundColor).opacity(0.82))
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.top, for: .alignment)
        .defaultScrollAnchor(navigation.following ? .bottom : .top, for: .sizeChanges)
        .onScrollGeometryChange(for: Bool.self, of: awayFromBottom) { _, away in
            navigation.updateDistance(away: away)
        }
        .onScrollPhaseChange { _, phase, context in
            if phase == .idle && navigation.scrolling { navigation.finishScroll(away: awayFromBottom(context.geometry)) }
            navigation.scrolling = phase == .tracking || phase == .interacting || phase == .decelerating
        }
        .onChange(of: results.revision) { previous, _ in
            if !results.filtered { showContext = false }
            reveal(navigation.update(from: previous, to: results), proxy: proxy)
        }
        .onChange(of: navigation.autoScroll) { _, follow in
            if follow { reveal(navigation.latest(in: results), proxy: proxy) }
        }
        .overlay(alignment: .bottom) {
            if navigation.showJump && !results.entries.isEmpty {
                Button("回到最新", systemImage: "arrow.down") {
                    reveal(navigation.latest(in: results), proxy: proxy)
                }
                .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.bottom, AppTokens.rowGap)
            }
        }
    }

    private func awayFromBottom(_ geometry: ScrollGeometry) -> Bool {
        geometry.contentSize.height > geometry.containerSize.height &&
            geometry.contentSize.height - geometry.containerSize.height - geometry.contentOffset.y > 24
    }

    private func reveal(_ destination: RunnerLogNavigation.Destination?, proxy: ScrollViewProxy) {
        switch destination {
        case .match(let id): proxy.scrollTo(id, anchor: .center)
        case .latest(let id): proxy.scrollTo(id, anchor: .bottom)
        case nil: break
        }
    }

    private func row(_ entry: RunnerLogEntry, current: Bool) -> some View {
        let time = entry.timestamp.formatted(date: .omitted, time: .standard)
        return HStack(alignment: .top, spacing: AppTokens.inlineGap) {
            Text(time).lineLimit(1).help(time)
                .foregroundStyle(.secondary).frame(width: 102, alignment: .leading)
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                .opacity(entry.isError ? 1 : 0).accessibilityHidden(!entry.isError).accessibilityLabel("错误输出")
            Text(verbatim: entry.message)
                .foregroundStyle(entry.isError ? Color.red.opacity(0.9) : Color(nsColor: .textColor))
                .accessibilityAddTraits(current ? .isSelected : [])
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(.callout.monospaced()).padding(.horizontal, AppTokens.compactMargin).padding(.vertical, 4)
        .overlay { if current { Rectangle().strokeBorder(Color.accentColor, lineWidth: 1).allowsHitTesting(false) } }
    }
}
