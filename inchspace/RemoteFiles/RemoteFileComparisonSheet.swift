import SwiftUI
import AppKit

struct RemoteFileComparisonSheet: View {
    @ObservedObject var editor: RemoteFileEditor
    let comparison: RemoteFileComparison
    @State private var current = 0
    @State private var confirming = false
    @State private var error: String?
    @State private var saved: URL?
    @State private var keptBoth = false

    private var diff: RemoteTextDifference { comparison.difference }
    private var target: Int? { diff.hunks.indices.contains(current) ? diff.hunks[current] : nil }
    private var endpoint: String? { editor.documents.first { $0.id == comparison.documentID }?.endpoint }
    private var destination: String { [endpoint, comparison.item.path].compactMap { $0 }.joined(separator: " · ") }

    var body: some View {
        AppEditorSheet("服务器文件已变化", subtitle: destination, width: 760, tool: .remoteFiles) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                TextDifferenceNavigation(diff: diff, current: $current, identicalText: "两份文本内容相同，无需回传。")
                HStack {
                    Label(endpoint ?? "服务器当前版本", systemImage: "server.rack").lineLimit(1).truncationMode(.middle)
                        .help(destination).frame(maxWidth: .infinity, alignment: .leading)
                    Label("本地副本 · 拟回传", systemImage: "desktopcomputer").frame(maxWidth: .infinity, alignment: .leading)
                }.font(.headline).padding(.horizontal, 8)
                TextDifferenceRows(diff: diff, target: target).frame(height: 252)
                if diff.escapesLiteralMarkers {
                    Text(TextDifferenceRows.literalMarkerHint).font(.callout).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red).lineLimit(2).help(error) }
                else if let saved {
                    HStack {
                        Label("副本已保存在本机，服务器文件未更改", systemImage: "checkmark.circle")
                        Button("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([saved]) }
                    }
                } else {
                    Text(diff.segmented ? "长文本分段显示。保留两份会把服务器版本另存到本地副本旁。" : "颜色和符号表示回传后的变化。保留两份会将服务器版本另存到本地副本旁。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }.padding([.horizontal, .bottom], AppTokens.compactMargin)
        } footer: {
            Button("保留两份") {
                do { saved = try editor.keepBoth(comparison); keptBoth = true; error = nil }
                catch { self.error = error.localizedDescription }
            }.disabled(keptBoth)
            Menu("另存为…") {
                Button("服务器版本…") { save(remote: true) }
                Button("本地副本…") { save(remote: false) }
            }.fixedSize()
            Spacer()
            Button("关闭", role: .cancel) { editor.review = nil }.keyboardShortcut(.cancelAction)
            Button("用本地副本回传…", role: .destructive) { confirming = true }
                .disabled(!editor.canReplace(comparison) || diff.hunks.isEmpty)
        }
        .confirmationDialog("确认替换服务器文件？", isPresented: $confirming, titleVisibility: .visible) {
            Button("替换并回传", role: .destructive) { editor.replaceAfterReview(comparison) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将使用已核对的本地副本覆盖 \(destination)。回传前会重新核对两份内容。")
        }
    }

    private func save(remote: Bool) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(remote ? "服务器" : "本地")-\(comparison.item.name).txt"
        panel.message = "将保存核对时的副本。请选择新的文件名，已有文件不会被替换。"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try editor.saveCopy(comparison, remote: remote, to: url); saved = url; error = nil }
        catch { self.error = error.localizedDescription }
    }
}
