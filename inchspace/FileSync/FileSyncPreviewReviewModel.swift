import Foundation
import Observation

/// Directory review and transfer estimates use the same loaded snapshot.
/// Neither opening a subpage nor returning to the preview can start a load.
@MainActor @Observable final class FileSyncPreviewReviewModel {
    typealias Loader = @MainActor (PendingHostTrust?) async throws -> FileSyncPreview
    typealias Builder = @Sendable (FileSyncPreview) async throws -> FileSyncDirectoryReview

    private enum Review {
        case building, ready(FileSyncDirectoryReview), failed
    }

    private enum Stage {
        case idle, loading, trust(PendingHostTrust), failure(String)
        case ready(FileSyncPreview), reviewing(FileSyncPreview, Review), estimating(FileSyncPreview), invalidated
    }

    let requestID: UUID
    private let isCurrent: @MainActor () -> Bool
    private let load: Loader
    private let build: Builder
    @ObservationIgnored private var worker: Task<Void, Never>?
    private var stage = Stage.idle
    private(set) var attempt = UUID()

    init(requestID: UUID, isCurrent: @escaping @MainActor () -> Bool, load: @escaping Loader,
         build: @escaping Builder = { try await FileSyncDirectoryReview.build($0) }) {
        self.requestID = requestID
        self.isCurrent = isCurrent
        self.load = load
        self.build = build
    }

    isolated deinit { worker?.cancel() }

    var preview: FileSyncPreview? {
        switch stage {
        case .ready(let preview), .reviewing(let preview, _), .estimating(let preview): preview
        default: nil
        }
    }
    var failure: String? { if case .failure(let message) = stage { message } else { nil } }
    var pendingTrust: PendingHostTrust? { if case .trust(let pending) = stage { pending } else { nil } }
    var invalidated: Bool { if case .invalidated = stage { true } else { false } }
    var isReviewing: Bool { if case .reviewing = stage { true } else { false } }
    var isBuilding: Bool { if case .reviewing(_, .building) = stage { true } else { false } }
    var review: FileSyncDirectoryReview? {
        if case .reviewing(_, .ready(let review)) = stage { review } else { nil }
    }
    var reviewError: String? {
        if case .reviewing(_, .failed) = stage { "无法汇总目录，请返回预览后重试。" } else { nil }
    }
    var estimateBytes: Int64? {
        if case .estimating(let preview) = stage { preview.totalBytes } else { nil }
    }

    @discardableResult
    func start() -> Task<Void, Never>? {
        guard case .idle = stage, valid(attempt) else { return nil }
        return beginLoad(accepting: nil)
    }

    @discardableResult
    func restart(_ attempt: UUID) -> Task<Void, Never>? {
        guard valid(attempt) else { return nil }
        switch stage {
        case .ready, .failure: return beginLoad(accepting: nil)
        default: return nil
        }
    }

    @discardableResult
    func acceptTrust(_ id: UUID, attempt: UUID) -> Task<Void, Never>? {
        guard valid(attempt), case .trust(let pending) = stage, pending.id == id else { return nil }
        return beginLoad(accepting: pending)
    }

    private func beginLoad(accepting trust: PendingHostTrust?) -> Task<Void, Never> {
        transition(to: .loading)
        let task = Task { [weak self, load, attempt] in
            guard self?.valid(attempt) == true else { return }
            do {
                try Task.checkCancellation()
                let snapshot = try await load(trust)
                self?.finish(.ready(snapshot), attempt: attempt)
            } catch RemoteFileError.hostNotTrusted(let pending), RemoteFileError.hostKeyChanged(let pending) {
                self?.finish(.trust(pending), attempt: attempt)
            } catch {
                let message = error is CancellationError ? "预览已取消，请重新预览。" : error.localizedDescription
                self?.finish(.failure(message), attempt: attempt)
            }
        }
        worker = task
        return task
    }

    @discardableResult
    func openReview(_ attempt: UUID) -> Task<Void, Never>? {
        guard valid(attempt), case .ready(let preview) = stage, preview.count > 0 else { return nil }
        transition(to: .reviewing(preview, .building))
        let task = Task { [weak self, build, attempt = self.attempt] in
            guard self?.valid(attempt) == true else { return }
            do {
                try Task.checkCancellation()
                let result = try await build(preview)
                self?.finish(.reviewing(preview, .ready(result)), attempt: attempt)
            } catch {
                self?.finish(.reviewing(preview, .failed), attempt: attempt)
            }
        }
        worker = task
        return task
    }

    func endReview(_ attempt: UUID) {
        guard valid(attempt), case .reviewing(let preview, _) = stage else { return }
        transition(to: .ready(preview))
    }

    func openEstimate(_ attempt: UUID) {
        guard valid(attempt), case .ready(let preview) = stage,
              preview.hasSourceSizes, preview.totalBytes > 0 else { return }
        transition(to: .estimating(preview))
    }

    func endEstimate(_ attempt: UUID) {
        guard valid(attempt), case .estimating(let preview) = stage else { return }
        transition(to: .ready(preview))
    }

    /// Consume the current whole-task confirmation before invoking the existing
    /// run action. An old button from before a review must not become valid again.
    func consumeRun(_ attempt: UUID) -> Bool {
        guard valid(attempt), case .ready(let preview) = stage, preview.count > 0 else { return false }
        invalidate()
        return true
    }

    func invalidate() {
        if !invalidated { transition(to: .invalidated) }
    }

    private func valid(_ attempt: UUID) -> Bool {
        guard !invalidated, self.attempt == attempt else { return false }
        guard isCurrent() else { invalidate(); return false }
        return true
    }

    private func transition(to next: Stage) {
        attempt = UUID()
        worker?.cancel()
        worker = nil
        stage = next
    }

    private func finish(_ result: Stage, attempt: UUID) {
        guard valid(attempt) else { return }
        worker = nil
        if !Task.isCancelled { stage = result }
        else if isReviewing { endReview(attempt) }
        else { invalidate() }
    }
}
