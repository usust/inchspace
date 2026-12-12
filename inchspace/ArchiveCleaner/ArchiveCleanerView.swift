import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor final class ArchiveCleaningQueue {
    enum Outcome { case saved(ArchiveCleaner.Result), unchanged, failed(String) }
    var saveMode: ArchiveCleaner.SaveMode = .inPlace
    private(set) var sources: [URL] = []
    private(set) var outcomes: [URL: Outcome] = [:]
    let batch = AppBatchOperation<URL>()

    var outputs: [URL] { sources.compactMap { if case let .saved(result) = outcomes[$0] { result.output } else { nil } } }

    func start(_ urls: [URL]) {
        guard !batch.running else { return }
        var seen = Set<URL>()
        let zips = urls.filter { $0.pathExtension.lowercased() == "zip" && seen.insert($0.standardizedFileURL).inserted }
        guard !zips.isEmpty else { return }
        sources = zips
        outcomes = [:]
        batch.run(ids: zips, title: "清理中") { [weak self] source in
            guard let self else { throw CancellationError() }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                let mode = saveMode
                let result = try await Task.detached(priority: .userInitiated) {
                    try ArchiveCleaner.clean(source, mode: mode)
                }.value
                if let result {
                    outcomes[source] = .saved(result)
                } else {
                    outcomes[source] = .unchanged
                    throw AppBatchSkip("\(source.lastPathComponent) 无需清理")
                }
            } catch let skip as AppBatchSkip { throw skip }
            catch {
                outcomes[source] = .failed(error.localizedDescription)
                throw SystemToolError(message: "\(source.lastPathComponent) · \(error.localizedDescription)")
            }
        }
    }
}

struct ArchiveCleanerView: WorkspacePage {
    @State private var queue = ArchiveCleaningQueue()

    var pageContent: some View {
        ArchiveCleanerContent(queue: queue, batch: queue.batch)
    }
}

struct ArchiveCleanerContent: View {
    @Bindable var queue: ArchiveCleaningQueue
    @ObservedObject var batch: AppBatchOperation<URL>
    @State private var choosingArchive = false
    @State private var isTargeted = false
    @State private var errorMessage: String?

    var body: some View {
        AppPage(.form) {
            if let errorMessage { AppBanner(errorMessage, severity: .error) }
            AppSection("保存方式", action: {
                Picker("保存方式", selection: $queue.saveMode) {
                    Text("直接修改原包").tag(ArchiveCleaner.SaveMode.inPlace)
                    Text("创建新副本").tag(ArchiveCleaner.SaveMode.copy)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(batch.running)
            }) { dropZone }
            AppBatchFeedback(operation: batch, resultText: { $0.replacingOccurrences(of: "清理中 · ", with: "").replacingOccurrences(of: "跳过", with: "无需清理") })
            if !queue.sources.isEmpty {
                AppSection("处理队列", action: {
                    if !queue.outputs.isEmpty {
                        Button("在访达中显示全部", systemImage: "folder") { NSWorkspace.shared.activateFileViewerSelecting(queue.outputs) }
                            .buttonStyle(WorkspaceOutlineButtonStyle())
                    }
                }) {
                    AppCard {
                        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                            ForEach(queue.sources, id: \.self) { source in
                                if source != queue.sources.first { Divider() }
                                ArchiveCleaningRow(source: source, outcome: queue.outcomes[source], running: batch.running)
                            }
                        }
                    }
                }
            }
        }
        .appWindowToolbar(.archiveCleaner, subtitle: "清理 ZIP 压缩包中的 macOS 元数据") {
            Button("选择压缩包…", systemImage: "folder") { choosingArchive = true }.appPrimaryToolbarAction().disabled(batch.running)
                .help(batch.running ? "正在处理队列" : "选择一个或多个 ZIP 压缩包").accessibilityLabel("选择 ZIP 压缩包")
        }
        .appCommands { if !batch.running { AppCommand("选择压缩包…", key: "n") { choosingArchive = true } } }
        .fileImporter(isPresented: $choosingArchive, allowedContentTypes: [.zip], allowsMultipleSelection: true) { selection in
            do { let urls = try selection.get(); errorMessage = nil; queue.start(urls) }
            catch { if (error as NSError).code != NSUserCancelledError { errorMessage = error.localizedDescription } }
        }
    }

    private var dropZone: some View {
        Button { choosingArchive = true } label: {
            AppCard {
                VStack(spacing: AppTokens.rowGap) {
                    OverviewToolIcon(.archiveCleaner, size: 56)
                    Text("拖入或点选 ZIP 压缩包").font(AppTokens.pageTitle)
                    Text(queue.saveMode == .inPlace ? "支持批量清理，直接更新原压缩包，不创建副本。" : "支持批量清理，保留原包，副本保存在同一文件夹。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.vertical, AppTokens.rowGap).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(AppCardButtonStyle())
        .disabled(batch.running)
        .overlay { if isTargeted { RoundedRectangle(cornerRadius: AppTokens.radiusCard).strokeBorder(Color.accentColor, lineWidth: 2) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !batch.running, urls.contains(where: { $0.pathExtension.lowercased() == "zip" }) else { return false }
            errorMessage = nil
            queue.start(urls)
            return true
        } isTargeted: { isTargeted = $0 }
    }
}

private struct ArchiveCleaningRow: View {
    let source: URL
    let outcome: ArchiveCleaningQueue.Outcome?
    let running: Bool
    @State private var expanded = false
    private let previewCount = 3

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text(source.lastPathComponent).fontWeight(.medium).lineLimit(1).truncationMode(.middle).help(source.path)
                Spacer()
                switch outcome {
                case .saved(let result):
                    Text("已删除 \(result.removedPaths.count) 项").monospacedDigit().foregroundStyle(.secondary)
                    AppStatusBadge(result.output == source ? "已修改原包" : "已创建副本", severity: .success)
                case .unchanged: Text("无需清理").foregroundStyle(.secondary)
                case .failed(let reason): AppStatusBadge("失败", severity: .error).help(reason)
                case nil: Text(running ? "等待处理" : "未执行").foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if case .saved(let result) = outcome {
                if result.output != source {
                    Label(result.output.lastPathComponent, systemImage: "doc.zipper")
                        .lineLimit(1).truncationMode(.middle).help(result.output.path)
                }
                let paths = result.removedPaths
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(paths.indices.prefix(expanded ? paths.count : previewCount), id: \.self) { index in
                        Label(paths[index], systemImage: paths[index].hasSuffix("/") ? "folder" : "doc")
                            .font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                if paths.count > previewCount {
                    Button(expanded ? "收起" : "显示其余 \(paths.count - previewCount) 项") { expanded.toggle() }
                        .buttonStyle(.link)
                }
            }
        }
        .font(.callout)
    }
}
