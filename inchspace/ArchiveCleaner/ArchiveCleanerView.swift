import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor final class ArchiveCleaningQueue {
    struct Preview {
        let source: URL
        let original: ArchiveCleaner.Original
        let matches: Int
    }
    enum Outcome { case saved(ArchiveCleaner.Result), preview(Preview), unchanged, failed(String) }
    var saveMode: ArchiveCleaner.SaveMode = .copy
    private(set) var sources: [URL] = []
    private(set) var outcomes: [URL: Outcome] = [:]
    private(set) var pending: [Preview] = []
    let batch = AppBatchOperation<URL>()

    var outputs: [URL] { sources.compactMap { if case let .saved(result) = outcomes[$0] { result.output } else { nil } } }
    var failedSources: [URL] { sources.filter { if case .failed = outcomes[$0] { return true }; return false } }
    var awaitingConfirmation: Bool { !pending.isEmpty }
    var confirmation: String {
        let names = pending.map { $0.source.lastPathComponent }
        let description = "将从这些原包中移除 \(pending.reduce(0) { $0 + $1.matches }) 个元数据条目，不会保留副本。"
        let failures = failedSources.count
        return AppBatchConfirmation.message(names: Set(names).count == names.count ? names : pending.map { $0.source.path },
            consequence: description + (failures > 0 ? "另有 \(failures) 个预览失败的压缩包不会修改。" : ""))
    }
    var resultText: String {
        let skipped = outcomes.values.filter { if case .unchanged = $0 { return true }; return false }.count
        let failures = failedSources.count
        let unprocessed = sources.count - outcomes.count
        return ["成功 \(outputs.count)", skipped > 0 ? "无需清理 \(skipped)" : nil,
                failures > 0 ? "失败 \(failures)" : nil, unprocessed > 0 ? "未执行 \(unprocessed)" : nil]
            .compactMap { $0 }.joined(separator: "，")
    }

    func start(_ urls: [URL]) {
        guard !batch.running, !awaitingConfirmation else { return }
        var seen = Set<URL>()
        let zips = urls.filter { $0.isFileURL && $0.pathExtension.lowercased() == "zip" && seen.insert($0.standardizedFileURL).inserted }
        guard !zips.isEmpty else { return }
        sources = zips
        outcomes = [:]
        prepare(zips)
    }

    func retryFailed() {
        guard !batch.running, !awaitingConfirmation else { return }
        prepare(failedSources)
    }

    private func configureRetry() {
        guard !failedSources.isEmpty else { return }
        batch.setRetryAction { [weak self] in self?.retryFailed() }
    }

    private func prepare(_ zips: [URL]) {
        guard !zips.isEmpty else { return }
        for source in zips { outcomes[source] = nil }
        guard saveMode == .inPlace else { clean(zips, originals: [:]); return }
        batch.run(ids: zips, title: "预览原包", operation: { [weak self] source in
            guard let self else { throw CancellationError() }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                let (original, count) = try await Task.detached(priority: .userInitiated) {
                    let original = try ArchiveCleaner.Original(at: source)
                    let preview = try ArchiveCleaner.preview(source, limits: original.limits(for: source))
                    return (original, preview.matched)
                }.value
                guard count > 0 else {
                    outcomes[source] = .unchanged
                    throw AppBatchSkip("\(source.lastPathComponent) 无需清理")
                }
                outcomes[source] = .preview(Preview(source: source, original: original, matches: count))
            } catch let skip as AppBatchSkip { throw skip }
            catch {
                outcomes[source] = .failed(error.localizedDescription)
                throw SystemToolError(message: "\(source.lastPathComponent) · \(error.localizedDescription)")
            }
        }, completion: { [weak self] _ in
            guard let self else { return }
            guard !batch.cancelling, batch.finished == zips.count else { cancelPreview(); return }
            configureRetry()
            pending = zips.compactMap { if case .preview(let item) = self.outcomes[$0] { item } else { nil } }
        })
    }

    func cancelPreview() {
        for source in sources { if case .preview = outcomes[source] { outcomes[source] = nil } }
        pending = []
        batch.dismiss()
    }

    func confirmPreview() {
        guard !batch.running, awaitingConfirmation, saveMode == .inPlace else { return }
        let originals = Dictionary(uniqueKeysWithValues: pending.map { ($0.source, $0.original) })
        let approved = pending.map(\.source)
        pending = []
        for source in approved { outcomes[source] = nil }
        clean(approved, originals: originals)
    }

    private func clean(_ zips: [URL], originals: [URL: ArchiveCleaner.Original]) {
        let mode = saveMode
        batch.run(ids: zips, title: "清理中", operation: { [weak self] source in
            guard let self else { throw CancellationError() }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    if mode == .copy { return try ArchiveCleaner.clean(source, mode: .copy) }
                    guard let original = originals[source] else { throw SystemToolError(message: "请先预览原包。") }
                    return try ArchiveCleaner.clean(source, mode: .inPlace, limits: original.limits(for: source))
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
        }, completion: { [weak self] _ in self?.configureRetry() })
    }
}

struct ArchiveCleanerView: WorkspacePage {
    let queue: ArchiveCleaningQueue

    var pageContent: some View {
        ArchiveCleanerContent(queue: queue, batch: queue.batch)
    }
}

struct ArchiveCleanerContent: View {
    @Bindable var queue: ArchiveCleaningQueue
    @ObservedObject var batch: AppBatchOperation<URL>
    @State private var choosingArchive = false
    @State private var confirmsOriginals = false
    @State private var isTargeted = false
    @State private var errorMessage: String?

    var body: some View {
        AppPage(.form) {
            if let errorMessage { AppBanner(errorMessage, severity: .error) }
            AppSection("保存方式", action: {
                Picker("保存方式", selection: $queue.saveMode) {
                    Text("创建新副本").tag(ArchiveCleaner.SaveMode.copy)
                    Text("修改原包").tag(ArchiveCleaner.SaveMode.inPlace)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(batch.running)
            }) { dropZone }
            if !queue.awaitingConfirmation {
                AppBatchFeedback(operation: batch, resultText: { _ in queue.resultText })
            }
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
        .onChange(of: queue.awaitingConfirmation, initial: true) { _, waiting in confirmsOriginals = waiting }
        .onChange(of: confirmsOriginals) { _, visible in
            if !visible, queue.awaitingConfirmation { queue.cancelPreview() }
        }
        .confirmationDialog("修改 \(queue.pending.count) 个原压缩包？", isPresented: $confirmsOriginals, titleVisibility: .visible) {
            Button("修改原包", role: .destructive, action: queue.confirmPreview)
            Button("取消", role: .cancel, action: queue.cancelPreview)
        } message: { Text(queue.confirmation) }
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
                    Text(queue.saveMode == .inPlace ? "先预览将移除的条目数量，确认后修改原包。" : "支持批量清理，保留原包，副本保存在同一文件夹。")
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
                case .preview(let item): Text("将移除 \(item.matches) 项").foregroundStyle(.secondary)
                case .unchanged: Text("无需清理").foregroundStyle(.secondary)
                case .failed(let reason): AppStatusBadge("失败", severity: .error).help(reason)
                case nil: Text(running ? "等待处理" : "未执行").foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            if case .failed(let reason) = outcome {
                Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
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
