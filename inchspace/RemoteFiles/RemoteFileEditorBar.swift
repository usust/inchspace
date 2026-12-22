import SwiftUI

struct RemoteFileEditorBar: View {
    @ObservedObject var editor: RemoteFileEditor
    let hasStaleServer: Bool

    var body: some View {
        if let document = editor.selected {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: AppTokens.inlineGap) {
                    selector(document)
                    Spacer(minLength: 0)
                    if document.task != nil {
                        ProgressView().controlSize(.small)
                        Text(document.publishing ? "正在完成…" : (document.hasCopy ? "正在核对并回传…" : "正在下载…"))
                    } else if let comparison = document.comparison {
                        AppStatusBadge("服务器已更改", severity: .warning)
                        Button("核对差异…") { editor.review = comparison }.buttonStyle(.borderedProminent)
                    } else if document.pending {
                        if document.canUpload && !hasStaleServer && !document.deferred {
                            Button("稍后") { editor.postpone(document) }
                            Button("回传到服务器") { editor.upload(document) }.buttonStyle(.borderedProminent)
                        } else {
                            AppStatusBadge("未回传", severity: .pending)
                            if !document.disconnected {
                                Button("回传") { editor.upload(document) }.disabled(!document.canUpload || hasStaleServer)
                            }
                        }
                    } else if document.hasCopy {
                        if document.matchedServer && !document.disconnected {
                            AppStatusBadge("核对一致，无需回传", severity: .success)
                        } else if document.uploaded && !document.disconnected {
                            AppStatusBadge("已回传", severity: .success)
                        } else {
                            Text(document.disconnected ? "已断开，副本留在本机" : "已打开本地副本").foregroundStyle(.secondary)
                        }
                    }
                    Menu {
                        if document.hasCopy {
                            Button("用文本编辑器重新打开", systemImage: "pencil") { editor.reopen(document) }
                            Button("在访达中显示副本", systemImage: "folder") {
                                NSWorkspace.shared.activateFileViewerSelecting([document.url])
                            }
                            Divider()
                        }
                        Button(document.hasCopy ? "结束编辑并保留副本" : "关闭", systemImage: "xmark") {
                            editor.requestFinish(document)
                        }.disabled(document.task != nil)
                    } label: {
                        Label("编辑选项", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                }
                if let message = document.message {
                    Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(AppSeverity.warning.color)
                        .textSelection(.enabled).lineLimit(3).help(message)
                } else if document.pending && !document.deferred && document.task == nil {
                    Text(document.disconnected || hasStaleServer
                         ? "原连接已失效。更改保留在本机，可从编辑选项中打开副本。"
                         : "已保存本地更改。是否替换 \(document.endpoint) 上的 \(document.item.path)？")
                    .foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                }
            }
            .font(.callout).controlSize(.small).padding(.horizontal, 12).padding(.vertical, 8)
            .background(AppTokens.surfaceInset)
            .sheet(item: $editor.review) { comparison in
                RemoteFileComparisonSheet(editor: editor, comparison: comparison).id(comparison.id)
            }
            .confirmationDialog("结束编辑并保留副本？", isPresented: Binding(
                get: { editor.pendingFinish != nil }, set: { if !$0 { editor.pendingFinish = nil } }
            ), titleVisibility: .visible, presenting: editor.pendingFinish) { target in
                Button("结束编辑", role: .destructive) { editor.finish(target) }
                Button("继续编辑", role: .cancel) {}
            } message: { target in
                Text("“\(target.item.name)”有改动尚未回传。结束后将停止跟踪，副本保留在 \(target.url.path)。")
            }
            Divider()
        }
    }

    @ViewBuilder
    private func selector(_ document: RemoteFileEditor.Document) -> some View {
        let label = Label(document.item.name, systemImage: "square.and.pencil")
            .lineLimit(1).truncationMode(.middle).help("\(document.endpoint) · \(document.item.path)")
        if editor.documents.count > 1 {
            Menu {
                ForEach(editor.documents) { item in
                    Button {
                        editor.selection = item.id
                    } label: {
                        Label("\(item.pending ? "未回传 · " : "")\(item.endpoint) · \(item.item.path)",
                              systemImage: item.id == document.id ? "checkmark" : "doc.text")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    label
                    let pending = editor.documents.filter(\.pending).count
                    Text(pending > 0 ? "\(pending) 个未回传" : "\(editor.documents.count) 个文件").font(.caption)
                }
            }.menuStyle(.borderlessButton).accessibilityLabel("切换编辑中的文件")
        } else {
            label
        }
    }
}
