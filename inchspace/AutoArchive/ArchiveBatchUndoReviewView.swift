import AppKit
import SwiftUI

struct ArchiveBatchUndoReviewView: View {
    @ObservedObject var model: ArchiveViewModel
    let request: ArchiveBatchUndoRequest
    let confirm: () -> Void
    let cancel: () -> Void

    private var batch: ArchiveBatchUndo { request.batch }
    private var root: String { request.scope.configuration.authorizedFolders.first?.url.path ?? "" }
    private var notice: String {
        let movesFolder = batch.actions.contains { action in
            if case .directory(let operation) = action { return operation.action == .move }
            return false
        }
        return "包含整批，不受当前选择或搜索限制。" + (movesFolder ? "移回文件夹包含当前内容。" : "") +
            "原位置被占用等情况会停止，保留已完成项。"
    }

    var body: some View {
        let canConfirm = model.canConfirmBatch(request)
        let workspace = DirectoryComparison.displayPath(Data(root.utf8))
        let date = batch.createdAt.formatted(date: .abbreviated, time: .standard)
        AppEditorSheet("核对整批撤销", subtitle: "整理时间 \(date)", width: 520, tool: .autoArchive) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                Label(workspace, systemImage: "folder").font(.callout.monospaced()).lineLimit(1)
                    .truncationMode(.middle).help(workspace).accessibilityLabel("工作区 \(workspace)")
                Text(notice)
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Text("执行顺序 · \(batch.actions.count) 项").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    if batch.alreadyUndone > 0 { Text("已撤销 \(batch.alreadyUndone) 项").foregroundStyle(.secondary) }
                    if batch.skipped > 0 { Text("跳过 \(batch.skipped) 项").foregroundStyle(.secondary) }
                }
                .font(.callout).monospacedDigit()
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppTokens.rowGap) {
                        ForEach(batch.actions.indices, id: \.self) { index in
                            if index != 0 { Divider() }
                            ArchiveBatchUndoActionRow(number: index + 1, action: batch.actions[index], root: root)
                        }
                    }
                    .padding(AppTokens.rowGap)
                }
                .frame(height: batch.actions.count == 1 ? 110 : 166)
                .appSurface(cornerRadius: AppTokens.radiusCard)
                if !canConfirm {
                    Label("工作区忙碌或内容已变化，请关闭后重新核对。", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button("撤销整批（\(batch.actions.count) 项）", role: .destructive, action: confirm).disabled(!canConfirm)
        }
        .background { ArchiveBatchReviewClose(cancel: cancel).allowsHitTesting(false) }
    }
}

// Closing a sheet, its inspector or the host window directly can skip SwiftUI's onDismiss.
private struct ArchiveBatchReviewClose: NSViewRepresentable {
    let cancel: () -> Void

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        NotificationCenter.default.addObserver(view, selector: #selector(Observer.willClose(_:)),
                                               name: NSWindow.willCloseNotification, object: nil)
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.cancel = cancel }

    final class Observer: NSView {
        var cancel: (() -> Void)?

        @objc func willClose(_ notification: Notification) {
            guard let closed = notification.object as? NSWindow else { return }
            var current = window
            while let ancestor = current {
                if ancestor === closed { cancel?(); return }
                current = ancestor.sheetParent
            }
        }
    }
}

private struct ArchiveBatchUndoActionRow: View {
    let number: Int
    let action: ArchiveBatchUndo.Action
    let root: String

    var body: some View {
        HStack(alignment: .top, spacing: AppTokens.inlineGap) {
            Text("\(number)").font(.callout.monospacedDigit().weight(.semibold)).foregroundStyle(.secondary).fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.callout.weight(.medium))
                Text(verbatim: detail).font(.callout.monospaced()).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第 \(number) 步，\(title)，\(detail)")
    }

    private var title: String {
        switch action {
        case .file: "恢复文件原位置和名称"
        case let .directory(operation):
            switch operation.action {
            case .move: "移回文件夹，包含当前内容"
            case .create: "删除新建的文件夹（仅限仍为空时）"
            case .removeEmpty: "恢复已移除的空文件夹"
            }
        }
    }

    private var detail: String {
        switch action {
        case let .file(operation):
            return "从  \(relative(operation.destination))\n到  \(relative(operation.source))"
        case let .directory(operation):
            switch operation.action {
            case .move:
                return "从  \(relative(operation.target))\n到  \(operation.source.map { relative($0) } ?? "原位置")"
            case .create, .removeEmpty:
                return relative(operation.target)
            }
        }
    }

    private func relative(_ url: URL) -> String {
        let path = url.path.utf8
        let prefix = (root + "/").utf8
        guard path.starts(with: prefix) else { return "工作区根目录" }
        return DirectoryComparison.displayPath(Data(path.dropFirst(prefix.count)))
    }
}
