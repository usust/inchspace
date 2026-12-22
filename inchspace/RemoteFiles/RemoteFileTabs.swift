import SwiftUI

struct RemoteFileTabs: View {
    @ObservedObject var workspace: RemoteFileWorkspace
    @ObservedObject var transfers: TransferManager

    var body: some View {
        let counts = self.counts
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 6) {
                        ForEach(workspace.tabs) { tab in
                            RemoteFileTab(model: tab, editor: tab.editor, selected: tab === workspace.active,
                                          count: counts[tab.connectionGeneration, default: 0],
                                          select: { workspace.select(tab) }, close: { workspace.requestClose(tab) })
                                .id(tab.id)
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onChange(of: workspace.active.id, initial: true) { _, id in proxy.scrollTo(id) }
            }
            Button("新建 SFTP 标签页", systemImage: "plus", action: workspace.newTab)
                .labelStyle(.iconOnly).buttonStyle(.borderless).help("新建 SFTP 标签页（⌘T）")
                .frame(width: 24, height: 24)
        }
        .padding(.horizontal, 12).padding(.vertical, 6).background(AppTokens.surfaceInset)
        .confirmationDialog("关闭“\(workspace.pendingClose?.selectedServer?.name ?? "远程文件")”标签页？", isPresented: Binding(
            get: { workspace.pendingClose != nil }, set: { if !$0 { workspace.pendingClose = nil } }
        ), titleVisibility: .visible, presenting: workspace.closeReview) { review in
            Button("关闭标签页") { workspace.confirmClose(review) }
            Button("保留标签页", role: .cancel) { workspace.pendingClose = nil }
        } message: { review in
            let edits = review.edits.count
            Text((edits > 0 ? "有 \(edits) 份编辑尚未回传。关闭后将停止跟踪，本地副本会保留。\n" : "") + "可续传的文件将在重连原服务器后自动继续。其他任务会停止，正在替换的文件会继续收尾。")
        }
        Divider()
    }

    private var counts: [UUID: Int] {
        transfers.transfers.reduce(into: [:]) { result, transfer in
            if let generation = transfer.connectionGeneration, transfer.canCancel || transfer.isPublishing || transfer.hasPartialData {
                result[generation, default: 0] += 1
            }
        }
    }
}

private struct RemoteFileTab: View {
    @ObservedObject var model: RemoteFileViewModel
    @ObservedObject var editor: RemoteFileEditor
    let selected: Bool
    let count: Int
    let select: () -> Void
    let close: () -> Void

    private var title: String { model.selectedServer?.name ?? "新建连接" }
    private var detail: String {
        var lines = [model.selectedServer?.endpoint ?? title, model.connectionState.title]
        if let jump = model.selectedJumpHost { lines.append("经由 \(jump.server.endpoint)") }
        if model.connectionState == .connected { lines.append(model.remotePath) }
        if editor.hasPendingChanges { lines.append("有本地更改未回传") }
        if count > 0 { lines.append("\(count) 项传输未完成") }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        HStack(spacing: 6) {
            Button(action: select) {
                HStack(spacing: 6) {
                    status
                    Text(title).lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
                    if count + model.checkingUploads > 0 {
                        Text("\(count + model.checkingUploads)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .padding(.horizontal, 5).background(.quaternary, in: Capsule())
                    }
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(detail).accessibilityValue(detail)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button(action: close) {
                Image(systemName: "xmark").font(.caption).frame(width: 22, height: 22).contentShape(Rectangle())
            }
                .buttonStyle(.borderless).foregroundStyle(.secondary).accessibilityLabel("关闭\(title)标签页")
                .help("关闭此标签页")
        }
        .font(.callout.weight(selected ? .semibold : .regular))
        .padding(.leading, 10).padding(.trailing, 4).frame(height: 28)
        .background(selected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 7))
    }

    @ViewBuilder private var status: some View {
        if editor.hasPendingChanges {
            Image(systemName: "square.and.pencil").foregroundStyle(.orange).accessibilityLabel("有更改未回传")
        } else if model.pendingTrust != nil || model.pendingConflict != nil {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.orange).accessibilityLabel("等待确认")
        } else if model.connectionState == .connecting || editor.hasActiveTransfers {
            ProgressView().controlSize(.mini)
        } else if case .failed = model.connectionState {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.red).accessibilityLabel("连接失败")
        } else {
            Image(systemName: model.selectedJumpHost == nil ? "server.rack" : "arrow.triangle.branch")
                .foregroundStyle(selected ? Color.accentColor : .secondary)
        }
    }
}
