import Combine
import SwiftUI

struct FileSyncPreviewSheet: View {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    let request: FileSyncPreviewRequest
    let close: () -> Void
    let run: (() -> Void)?
    @State private var model: FileSyncPreviewReviewModel
    @State private var observer: AnyCancellable?
    @State private var query = ""
    @State private var kind: FileSyncPreview.Kind?
    @State private var page = 0

    init(store: FileSyncStore, manager: ServerManager, request: FileSyncPreviewRequest,
         close: @escaping () -> Void, run: (() -> Void)? = nil) {
        self.store = store
        self.manager = manager
        self.request = request
        self.close = close
        self.run = run
        _model = State(initialValue: FileSyncPreviewReviewModel(requestID: request.id, isCurrent: {
            store.isReady(for: manager) && store.isCurrent(request)
        }, load: { trust in
            try await store.preview(request, accepting: trust)
        }))
    }

    var body: some View {
        let attempt = model.attempt
        let live = model.requestID == request.id && store.isReady(for: manager) && store.isCurrent(request)
        VStack(spacing: 0) {
            if !live || model.invalidated {
                AppEditorSheet("预览已失效", tool: .fileSync) {
                    Text("同步任务、服务器配置或运行状态已变化。请核对后重新预览。")
                        .padding([.horizontal, .bottom], AppTokens.compactMargin)
                } footer: { closeButton(attempt) }
            } else if let pending = model.pendingTrust {
                AppTrustSheet(request: pending, confirmTitle: "信任并预览", cancel: { dismiss(attempt) }) {
                    model.acceptTrust(pending.id, attempt: attempt)
                }
            } else if let bytes = model.estimateBytes {
                FileSyncEstimateView(bytes: bytes) { model.endEstimate(attempt) }
                    .id(attempt)
            } else if let review = model.review {
                FileSyncDirectoryReviewView(review: review) { model.endReview(attempt) }
            } else if model.isReviewing {
                reviewProgress(attempt)
            } else {
                previewPage(attempt)
            }
        }
        .onAppear {
            guard live else { model.invalidate(); return }
            if observer == nil {
                observer = store.observePreview(request, for: manager) { [weak session = model] in session?.invalidate() }
            }
            model.start()
        }
        .onChange(of: live) { if !live { model.invalidate() } }
        .onChange(of: query) { page = 0 }
        .onChange(of: kind) { page = 0 }
        .onDisappear {
            observer = nil
            model.invalidate()
        }
    }

    private func reviewProgress(_ attempt: UUID) -> some View {
        AppEditorSheet("核对全部目录", subtitle: "按本次完整预览的首级目录汇总，不受预览筛选影响",
                       width: AppTokens.sheetWide, tool: .fileSync) {
            Group {
                if let error = model.reviewError { AppBanner(error, severity: .error) }
                else { ProgressView("正在汇总全部变更…").controlSize(.small) }
            }.padding(.horizontal, AppTokens.compactMargin).frame(maxWidth: .infinity).frame(height: 324)
        } footer: {
            Button("返回预览", systemImage: "chevron.backward") { model.endReview(attempt) }
                .keyboardShortcut(.cancelAction)
        }
        .interactiveDismissDisabled()
    }

    private func previewPage(_ attempt: UUID) -> some View {
        let preview = model.preview
        return AppEditorSheet("预览变更", subtitle: request.task.name, width: AppTokens.sheetWide, tool: .fileSync) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                LabeledContent(request.server.name, value: request.task.remotePath)
                    .lineLimit(1).truncationMode(.middle).help("\(request.server.endpoint) · \(request.task.remotePath)")
                LabeledContent("Mac", value: request.task.localPath)
                    .lineLimit(1).truncationMode(.middle).help(request.task.localPath)
                if let failure = model.failure {
                    ScrollView {
                        AppBanner(failure, severity: .error, retry: { restart(attempt) })
                    }.frame(height: 132)
                } else if let preview {
                    report(preview, attempt: attempt)
                } else {
                    ProgressView("正在比较服务器与本地目录…").controlSize(.small)
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
                Text(run == nil ? "预览不会更改文件或自动计划。实际变更以同步时的目录内容为准。" : "筛选和翻页仅用于核对。同步会处理整个任务，实际变更以执行时为准。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            if let preview, preview.count > 0 {
                Button("核对全部目录…", systemImage: "folder") { model.openReview(attempt) }
                    .help("按首级目录汇总本次预览的全部变更，保留当前筛选和页码")
                Spacer()
            }
            closeButton(attempt)
            if let preview {
                Button("重新预览") { restart(attempt) }
                if let run {
                    Button(runTitle(preview)) {
                        guard model.consumeRun(attempt) else { return }
                        run()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(request.task.deletesLocalFiles || preview.counts[.delete] != nil ? .red : Color.accentColor)
                    .disabled(preview.count == 0)
                }
            }
        }
    }

    private func closeButton(_ attempt: UUID) -> some View {
        Button("关闭", role: .cancel) { dismiss(attempt) }.keyboardShortcut(.cancelAction)
    }

    private func dismiss(_ attempt: UUID) {
        guard model.attempt == attempt else { return }
        model.invalidate()
        close()
    }

    private func runTitle(_ report: FileSyncPreview) -> String {
        if request.task.deletesLocalFiles || report.counts[.delete] != nil { return "同步全部并跟随删除" }
        return report.counts[.replace] == nil ? "同步全部" : "同步全部并覆盖同名项"
    }

    private func restart(_ attempt: UUID) {
        guard model.restart(attempt) != nil else { return }
        query = ""; kind = nil; page = 0
    }

    @ViewBuilder private func report(_ preview: FileSyncPreview, attempt: UUID) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: AppTokens.cardPadding) {
                changeCounts(preview)
                Spacer(minLength: 0)
                sourceTotal(preview, attempt: attempt)
            }
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                changeCounts(preview)
                sourceTotal(preview, attempt: attempt)
            }
        }
        .font(.body.weight(.medium)).monospacedDigit()

        let result = preview.page(page, matching: query, kind: kind)
        HStack {
            LocalToolSearchField(prompt: "搜索全部路径", text: $query, findTitle: "搜索变更路径")
                .help("按原始路径搜索。列表会转义反斜杠和不可见字符。")
            Picker("变更类型", selection: $kind) {
                Text("全部类型").tag(FileSyncPreview.Kind?.none)
                ForEach(FileSyncPreview.Kind.allCases, id: \.self) { kind in
                    Text(kind.rawValue).tag(Optional(kind))
                }
            }.labelsHidden().fixedSize()
            Spacer()
            Text("\(result.count) 项 · \(result.index + 1)/\(result.pages) 页").monospacedDigit().fixedSize().foregroundStyle(.secondary)
            ControlGroup {
                Button("上一页", systemImage: "chevron.left") { page -= 1 }.disabled(result.index == 0)
                Button("下一页", systemImage: "chevron.right") { page += 1 }.disabled(result.index + 1 == result.pages)
            }.labelStyle(.iconOnly).fixedSize()
        }
        List(result.rows) { change in
            HStack(spacing: AppTokens.rowGap) {
                Text(change.kind.rawValue).frame(width: 58, alignment: .leading)
                    .foregroundStyle(change.kind == .delete ? Color.red : change.kind == .replace ? .orange : .secondary)
                let displayPath = FileSyncDirectoryReview.display(change.path)
                Text(verbatim: displayPath).lineLimit(1).truncationMode(.middle)
                    .help(Text(verbatim: displayPath))
                Spacer()
                if let bytes = change.bytes { Text(size(bytes)).monospacedDigit().foregroundStyle(.secondary) }
            }.font(.callout)
        }
        .id(result.rows.first?.id).listStyle(.inset).frame(height: 166).appSurface()
        .overlay {
            if preview.count == 0 { Text("未发现需要同步的变更").foregroundStyle(.secondary) }
            else if result.rows.isEmpty { Button("无匹配变更，清除筛选") { query = ""; kind = nil } }
        }
        if let note = preview.note {
            Label(note, systemImage: "info.circle").lineLimit(2).help(note).font(.callout)
        }
    }

    private func changeCounts(_ preview: FileSyncPreview) -> some View {
        HStack(spacing: AppTokens.cardPadding) {
            ForEach(FileSyncPreview.Kind.allCases, id: \.self) { kind in
                let count = preview.counts[kind, default: 0]
                if kind != .metadata || count > 0 {
                    Button("\(kind.rawValue) \(count)") { self.kind = self.kind == kind ? nil : kind }
                        .buttonStyle(.plain).disabled(count == 0)
                        .foregroundStyle(kind == .delete && count > 0 ? Color.red : .primary)
                        .underline(self.kind == kind).help("只查看\(kind.rawValue)项目，再次点击显示全部类型")
                }
            }
        }
    }

    @ViewBuilder private func sourceTotal(_ preview: FileSyncPreview, attempt: UUID) -> some View {
        if preview.hasSourceSizes {
            HStack(spacing: AppTokens.inlineGap) {
                Text("已知源文件合计 \(size(preview.totalBytes))")
                    .help("已知源文件合计 \(preview.totalBytes) 字节。网络传输量和本机空间变化以实际同步为准。")
                if preview.totalBytes > 0 {
                    Button("估算用时…", systemImage: "gauge.with.dots.needle.67percent") {
                        model.openEstimate(attempt)
                    }
                    .buttonStyle(.link)
                    .help("按本次完整预览中已知源文件合计估算传输用时")
                }
            }
        } else {
            Text("无已知源文件大小")
                .help("本次预览没有提供源文件大小，无法估算传输用时。")
        }
    }

    private func size(_ bytes: Int64) -> String {
        bytes < 1_000 ? "\(bytes) B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
