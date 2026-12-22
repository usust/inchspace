import SwiftUI

struct FileSyncPreviewSheet: View {
    @ObservedObject var store: FileSyncStore
    @ObservedObject var manager: ServerManager
    let request: FileSyncPreviewRequest
    let close: () -> Void
    var run: (() -> Void)?
    @State private var preview: FileSyncPreview?
    @State private var failure: String?
    @State private var pendingTrust: PendingHostTrust?
    @State private var acceptedTrust: PendingHostTrust?
    @State private var attempt = UUID()
    @State private var query = ""
    @State private var kind: FileSyncPreview.Kind?
    @State private var page = 0

    var body: some View {
        VStack(spacing: 0) {
            if !store.isReady(for: manager) || !store.isCurrent(request) {
                AppEditorSheet("预览已失效", tool: .fileSync) {
                    Text("同步任务、服务器配置或运行状态已变化。请核对后重新预览。")
                        .padding([.horizontal, .bottom], AppTokens.compactMargin)
                } footer: { closeButton }
            } else if let pendingTrust {
                AppTrustSheet(request: pendingTrust, confirmTitle: "信任并预览", cancel: close) {
                    acceptedTrust = pendingTrust
                    self.pendingTrust = nil
                    attempt = UUID()
                }
            } else {
                AppEditorSheet("预览变更", subtitle: request.task.name, width: AppTokens.sheetWide, tool: .fileSync) {
                    VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                        LabeledContent(request.server.name, value: request.task.remotePath)
                            .lineLimit(1).truncationMode(.middle).help("\(request.server.endpoint) · \(request.task.remotePath)")
                        LabeledContent("Mac", value: request.task.localPath)
                            .lineLimit(1).truncationMode(.middle).help(request.task.localPath)
                        if let failure {
                            ScrollView {
                                AppBanner(failure, severity: .error, retry: restart)
                            }.frame(height: 132)
                        } else if let preview {
                            report(preview)
                        } else {
                            ProgressView("正在比较服务器与本地目录…").controlSize(.small)
                                .frame(maxWidth: .infinity, minHeight: 120)
                        }
                        Text(run == nil ? "预览不会更改文件或自动计划。实际变更以同步时的目录内容为准。" : "筛选和翻页仅用于核对。同步会处理整个任务，实际变更以执行时为准。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    .padding([.horizontal, .bottom], AppTokens.compactMargin)
                } footer: {
                    closeButton
                    if let preview {
                        Button("重新预览", action: restart)
                        if let run {
                            Button(runTitle(preview)) {
                                guard store.isCurrent(request) else { return }
                                run()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(request.task.deletesLocalFiles || preview.counts[.delete] != nil ? .red : Color.accentColor)
                            .disabled(preview.count == 0)
                        }
                    }
                }
            }
        }
        .task(id: attempt) {
            let trust = acceptedTrust
            acceptedTrust = nil
            do { preview = try await store.preview(request, accepting: trust) }
            catch RemoteFileError.hostNotTrusted(let request), RemoteFileError.hostKeyChanged(let request) {
                pendingTrust = request
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    private var closeButton: some View {
        Button("关闭", role: .cancel, action: close).keyboardShortcut(.cancelAction)
    }

    private func runTitle(_ report: FileSyncPreview) -> String {
        if request.task.deletesLocalFiles || report.counts[.delete] != nil { return "同步全部并跟随删除" }
        return report.counts[.replace] == nil ? "同步全部" : "同步全部并覆盖同名项"
    }

    private func restart() {
        preview = nil
        failure = nil
        query = ""; kind = nil; page = 0
        attempt = UUID()
    }

    @ViewBuilder private func report(_ preview: FileSyncPreview) -> some View {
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
            Spacer()
            Text("传输文件合计 \(size(preview.totalBytes))")
        }.font(.body.weight(.medium)).monospacedDigit()

        let result = preview.page(page, matching: query, kind: kind)
        HStack {
            LocalToolSearchField(prompt: "搜索全部路径", text: $query, findTitle: "搜索变更路径")
                .onChange(of: query) { page = 0 }
            Picker("变更类型", selection: $kind) {
                Text("全部类型").tag(FileSyncPreview.Kind?.none)
                ForEach(FileSyncPreview.Kind.allCases, id: \.self) { kind in
                    Text(kind.rawValue).tag(Optional(kind))
                }
            }.labelsHidden().fixedSize().onChange(of: kind) { page = 0 }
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
                Text(change.path).lineLimit(1).truncationMode(.middle).help(change.path)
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

    private func size(_ bytes: Int64) -> String {
        bytes == 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
