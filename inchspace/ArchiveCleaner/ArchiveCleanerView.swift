import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable @MainActor final class ArchiveCleaningQueue {
    struct Preview: Identifiable {
        let source: URL
        let original: ArchiveCleaner.Original
        let displayName: String
        let total: Int
        let matches: Int
        let samples: [String]
        var id: URL { source }
        var remaining: Int { matches - samples.count }
        var willBeEmpty: Bool { total == matches }
    }

    struct Review: Identifiable {
        let id = UUID()
        let items: [Preview]
        let failedCount: Int
        let unchangedCount: Int
        var matches: Int { items.reduce(0) { $0 + $1.matches } }
        var emptyCount: Int { items.count(where: \.willBeEmpty) }
    }

    enum Outcome { case saved(ArchiveCleaner.Result), preview(Preview), unchanged, failed(String) }
    var saveMode: ArchiveCleaner.SaveMode = .copy {
        didSet {
            if saveMode != oldValue, let review { cancelPreview(review.id) }
        }
    }
    private(set) var sources: [URL] = []
    private(set) var outcomes: [URL: Outcome] = [:]
    private(set) var review: Review?
    let batch = AppBatchOperation<URL>()

    var outputs: [URL] { sources.compactMap { if case let .saved(result) = outcomes[$0] { result.output } else { nil } } }
    var failedSources: [URL] { sources.filter { if case .failed = outcomes[$0] { return true }; return false } }
    var pending: [Preview] { review?.items ?? [] }
    var awaitingConfirmation: Bool { review != nil }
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
        // A failing or unchanged package may share a name with one we will replace.
        let names = Dictionary(grouping: sources) { $0.lastPathComponent.lowercased() }
        batch.run(ids: zips, title: "预览原包", operation: { [weak self] source in
            guard let self else { throw CancellationError() }
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            do {
                let (original, preview) = try await Task.detached(priority: .userInitiated) {
                    let original = try ArchiveCleaner.Original(at: source)
                    let preview = try ArchiveCleaner.review(source, limits: original.limits(for: source))
                    return (original, preview)
                }.value
                guard preview.matched > 0 else {
                    outcomes[source] = .unchanged
                    throw AppBatchSkip("\(source.lastPathComponent) 无需清理")
                }
                let name = source.lastPathComponent
                let displayName = names[name.lowercased()]?.count == 1 ? name : source.path
                outcomes[source] = .preview(Preview(source: source, original: original, displayName: displayName,
                                                     total: preview.total, matches: preview.matched, samples: preview.samples))
            } catch let skip as AppBatchSkip { throw skip }
            catch {
                outcomes[source] = .failed(error.localizedDescription)
                throw SystemToolError(message: "\(source.lastPathComponent) · \(error.localizedDescription)")
            }
        }, completion: { [weak self] _ in
            guard let self else { return }
            guard !batch.cancelling, batch.finished == zips.count, saveMode == .inPlace else { discardPreview(); return }
            configureRetry()
            // A retry reviews only this attempt, even though the queue retains earlier outcomes.
            var items: [Preview] = [], failed = 0, unchanged = 0
            for source in zips {
                switch outcomes[source] {
                case .preview(let item): items.append(item)
                case .failed: failed += 1
                case .unchanged: unchanged += 1
                case .saved, nil: discardPreview(); return
                }
            }
            guard !items.isEmpty else { return }
            review = Review(items: items, failedCount: failed, unchangedCount: unchanged)
        })
    }

    private func discardPreview() {
        for source in sources { if case .preview = outcomes[source] { outcomes[source] = nil } }
        review = nil
        batch.dismiss()
    }

    func cancelPreview(_ id: UUID) {
        guard review?.id == id else { return }
        discardPreview()
    }

    func confirmPreview(_ id: UUID) {
        guard !batch.running, saveMode == .inPlace, let review, review.id == id else { return }
        let originals = Dictionary(uniqueKeysWithValues: review.items.map { ($0.source, $0.original) })
        let approved = review.items.map(\.source)
        self.review = nil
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
    @State private var isTargeted = false
    @State private var errorMessage: String?

    private var busy: Bool { batch.running || queue.awaitingConfirmation }

    var body: some View {
        AppPage(.form) {
            if let errorMessage { AppBanner(errorMessage, severity: .error) }
            AppSection("保存方式", action: {
                Picker("保存方式", selection: $queue.saveMode) {
                    Text("创建新副本").tag(ArchiveCleaner.SaveMode.copy)
                    Text("修改原包").tag(ArchiveCleaner.SaveMode.inPlace)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().disabled(busy)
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
            Button("选择压缩包…", systemImage: "folder") { choosingArchive = true }.appPrimaryToolbarAction().disabled(busy)
                .help(busy ? "正在处理队列" : "选择一个或多个 ZIP 压缩包").accessibilityLabel("选择 ZIP 压缩包")
        }
        .appCommands { if !busy { AppCommand("选择压缩包…", key: "n") { choosingArchive = true } } }
        .preference(key: WorkspaceEditorPresented.self, value: choosingArchive || queue.awaitingConfirmation)
        .sheet(item: .constant(queue.review), onDismiss: { [id = queue.review?.id] in
            // Dismissals belong to the displayed batch, even if a new preview is ready.
            if let id { queue.cancelPreview(id) }
        }) { review in
            ArchiveCleaningReviewView(review: review, confirm: { queue.confirmPreview(review.id) },
                                      cancel: { queue.cancelPreview(review.id) })
        }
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
                    Text(queue.saveMode == .inPlace ? "先核对待移除的元数据，确认后修改原包，不保留副本。" : "支持批量清理，保留原包，副本保存在同一文件夹。")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .padding(.vertical, AppTokens.rowGap).frame(maxWidth: .infinity)
            }
        }
        .buttonStyle(AppCardButtonStyle())
        .disabled(busy)
        .overlay { if isTargeted { RoundedRectangle(cornerRadius: AppTokens.radiusCard).strokeBorder(Color.accentColor, lineWidth: 2) } }
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy, urls.contains(where: { $0.pathExtension.lowercased() == "zip" }) else { return false }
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
