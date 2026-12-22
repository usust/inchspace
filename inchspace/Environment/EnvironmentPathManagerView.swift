import AppKit
import SwiftUI

struct EnvironmentPathManagerView: View {
    let service: EnvironmentVariableService
    let source: EnvironmentVariableSource
    let isPrivate: Bool
    var preview: EnvironmentWritePreview?
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var entries: [EnvironmentPathEntry] = []
    @State private var newPath = ""
    @State private var selectedID: UUID?
    @State private var errorMessage: String?
    @State private var revealed = false
    @State private var confirmsMerge = false

    var body: some View {
        ZStack {
            if isPrivate && !revealed {
                VStack(spacing: AppTokens.rowGap) {
                    AppEmptyState("PATH 中含敏感值", symbol: "eye.slash", description: "临时显示路径后可继续调整目录顺序。",
                                  actionTitle: "显示 15 秒") { revealed = true }
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                }.padding(AppTokens.pageMargin)
            } else { editor }
        }
        .frame(minWidth: 510, idealWidth: 640, minHeight: 360, idealHeight: 470)
        .onAppear { entries = service.pathEntries(from: source.value) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in revealed = false }
        .task(id: revealed) {
            guard revealed else { return }
            do { try await Task.sleep(for: .seconds(15)); revealed = false } catch { }
        }
    }

    private var editor: some View {
        VStack(spacing: 0) {
            AppFeatureTitle("PATH 查找顺序", subtitle: source.displayName, subtitleLineLimit: 1)
                .appFeatureHeaderBackground()

            List(selection: $selectedID) {
                ForEach(entries) { entry in
                    HStack(spacing: 12) {
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.tertiary)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.path).font(.body.monospaced()).lineLimit(1)
                                .truncationMode(.middle).help(entry.path)
                            Label(entry.exists ? "目录存在" : "目录不存在", systemImage: entry.exists ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(entry.exists ? AnyShapeStyle(.green) : AnyShapeStyle(.orange))
                        }
                        Spacer()
                    }
                    .tag(entry.id)
                    .padding(.vertical, 4)
                    .contextMenu {
                        Button("复制", systemImage: "doc.on.doc") { copy(entry.path) }
                        Button("在访达中显示", systemImage: "folder") { reveal(entry) }
                            .disabled(!entry.exists)
                        Divider()
                        Button("删除", role: .destructive) { entries.removeAll { $0.id == entry.id } }
                    }
                }
                .onMove { indexes, offset in entries.move(fromOffsets: indexes, toOffset: offset) }
            }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)

            Divider()
            VStack(spacing: 12) {
                if let preview {
                    Text(preview.consequence).font(.callout).foregroundStyle(preview.willBeOverridden ? Color.orange : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.caption).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    TextField("目录路径", text: $newPath)
                        .textFieldStyle(.roundedBorder)
                        .help("例如 /opt/homebrew/bin")
                        .onSubmit(addPath)
                    Button("选择…") { chooseDirectory() }
                    Button("添加", systemImage: "plus") { addPath() }
                        .disabled(newPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack {
                    Button { moveSelected(by: -1) } label: { Label("上移", systemImage: "arrow.up") }
                        .disabled(!canMoveSelected(by: -1))
                    Button { moveSelected(by: 1) } label: { Label("下移", systemImage: "arrow.down") }
                        .disabled(!canMoveSelected(by: 1))
                    Button("删除", systemImage: "trash", role: .destructive) {
                        entries.removeAll { $0.id == selectedID }
                    }
                    .disabled(selectedID == nil)
                    Spacer()
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("保存 PATH") {
                        if (preview?.replacedCount ?? 0) > 1 { confirmsMerge = true } else { save() }
                    }
                        .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                        .confirmationDialog("合并当前文件中的多条 PATH 定义？", isPresented: $confirmsMerge, titleVisibility: .visible) {
                            Button("合并并保存", action: save)
                            Button("取消", role: .cancel) {}
                        } message: { Text(preview?.consequence ?? "") }
                }
            }
            .padding(AppTokens.pageMargin)
        }
    }

    private func addPath() {
        do {
            entries = try service.addPathEntry(newPath, to: entries)
            newPath = ""
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
    }

    private func save() {
        do {
            try service.savePathEntries(entries, destination: source.fileURL, expected: preview)
            onSaved()
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }

    private func canMoveSelected(by offset: Int) -> Bool {
        guard let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }) else { return false }
        return entries.indices.contains(index + offset)
    }

    private func moveSelected(by offset: Int) {
        guard let selectedID, let index = entries.firstIndex(where: { $0.id == selectedID }),
              entries.indices.contains(index + offset) else { return }
        withAnimation(reduceMotion ? nil : AppMotion.feedback) { entries.swapAt(index, index + offset) }
    }

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { newPath = url.path; addPath() }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func reveal(_ entry: EnvironmentPathEntry) {
        let path = entry.path.hasPrefix("~/")
            ? service.homeDirectory.path + String(entry.path.dropFirst())
            : entry.path
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }
}
