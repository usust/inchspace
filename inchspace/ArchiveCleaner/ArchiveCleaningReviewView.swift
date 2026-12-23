import AppKit
import SwiftUI

struct ArchiveCleaningReviewView: View {
    let review: ArchiveCleaningQueue.Review
    let confirm: () -> Void
    let cancel: () -> Void

    var body: some View {
        AppEditorSheet("核对原包修改", subtitle: "预计从 \(review.items.count) 个压缩包中移除 \(review.matches) 个元数据条目", tool: .archiveCleaner) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                HStack {
                    Text("确认后将直接修改原文件，不保留副本。").fontWeight(.medium)
                    if review.emptyCount > 0 {
                        Spacer()
                        AppStatusBadge("\(review.emptyCount) 个原包清理后为空", severity: .warning)
                    }
                }
                if let skipped {
                    Text(skipped).font(.callout).foregroundStyle(.secondary)
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppTokens.rowGap) {
                        ForEach(review.items) { item in
                            if item.id != review.items.first?.id { Divider() }
                            ArchiveCleaningReviewRow(item: item)
                        }
                    }.padding(AppTokens.rowGap)
                }
                .frame(minHeight: 110, idealHeight: review.items.count == 1 ? 140 : 240, maxHeight: 260)
                .clipShape(.rect(cornerRadius: AppTokens.radiusCard)).appSurface()
            }.padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button("修改 \(review.items.count) 个原包", role: .destructive, action: confirm)
        }
        .background { ArchiveReviewWindowClose(cancel: cancel).allowsHitTesting(false) }
    }

    private var skipped: String? {
        let counts = [review.failedCount > 0 ? "\(review.failedCount) 个预览失败" : nil,
                      review.unchangedCount > 0 ? "\(review.unchangedCount) 个无需清理" : nil].compactMap { $0 }
        return counts.isEmpty ? nil : "另有 \(counts.joined(separator: "、"))，不会修改。"
    }
}

// Closing the NSWindow directly can bypass SwiftUI's sheet dismissal callbacks.
private struct ArchiveReviewWindowClose: NSViewRepresentable {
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
            guard let window, let closed = notification.object as? NSWindow,
                  closed === window || closed === window.sheetParent else { return }
            cancel?()
        }
    }
}

private struct ArchiveCleaningReviewRow: View {
    let item: ArchiveCleaningQueue.Preview

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item.source.lastPathComponent).font(.headline)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .help(item.source.path).accessibilityAddTraits(.isHeader)
                Spacer()
                Text("共 \(item.total) 项，移除 \(item.matches) 项").monospacedDigit().fixedSize()
                if item.willBeEmpty { AppStatusBadge("清理后为空", severity: .warning).fixedSize() }
            }
            if item.displayName != item.source.lastPathComponent {
                Label(item.source.deletingLastPathComponent().path, systemImage: "folder")
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(item.samples.indices, id: \.self) { index in
                    let path = item.samples[index]
                    Label(path, systemImage: path.hasSuffix("/") ? "folder" : "doc")
                        .font(.callout.monospaced()).fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if item.remaining > 0 { Text("另有 \(item.remaining) 项未列出") }
            }.foregroundStyle(.secondary)
        }.font(.callout)
    }
}
