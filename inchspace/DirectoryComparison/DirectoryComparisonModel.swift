import Foundation
import Observation

@MainActor @Observable final class DirectoryComparisonModel {
    typealias Scanner = @Sendable (URL, URL, @escaping @Sendable (Int) -> Void) async throws -> DirectoryComparison.Snapshots
    private let scanner: Scanner
    private var folders: [DirectoryComparison.Side: URL] = [:]
    private var scanning: Task<Void, Never>?
    private var filtering: Task<Void, Never>?
    @ObservationIgnored private var scanID: UUID?
    @ObservationIgnored private var pageID: UUID?

    private(set) var isCancelling = false
    private(set) var progress = 0
    private(set) var wasCancelled = false
    private(set) var message: String?
    private(set) var report: DirectoryComparison.Report?
    private(set) var page = DirectoryComparison.Page.empty
    var query = "" {
        didSet { if oldValue != query { loadPage(0) } }
    }
    var filter = DirectoryComparison.Filter.differences {
        didSet { if oldValue != filter { loadPage(0) } }
    }

    init(scanner: @escaping Scanner = { try await DirectoryScanner.scan($0, $1, progress: $2) }) {
        self.scanner = scanner
    }

    isolated deinit {
        scanning?.cancel()
        filtering?.cancel()
    }

    var isRunning: Bool { scanning != nil }
    var isFiltering: Bool { filtering != nil }
    var canStart: Bool {
        guard !isRunning, let a = folders[.a], let b = folders[.b] else { return false }
        return !a.path.utf8.elementsEqual(b.path.utf8)
    }

    func url(_ side: DirectoryComparison.Side) -> URL? { folders[side] }

    func setFolder(_ url: URL, for side: DirectoryComparison.Side) {
        guard !isRunning else { return }
        resetReport()
        guard url.isFileURL, [nil, "", "localhost"].contains(url.host?.lowercased()) else {
            folders[side] = nil
            message = "请选择本机目录。"
            return
        }
        folders[side] = url
        if folders.count == 2, !canStart { message = "请选择两个不同的目录。" }
    }

    func start() {
        guard canStart, let a = folders[.a], let b = folders[.b] else { return }
        resetReport()
        let id = UUID()
        scanID = id
        scanning = Task { [weak self, scanner] in
            // Even after cancellation, wait for the previous reader to release
            // its directory descriptors before accepting another scan.
            defer {
                self?.scanning = nil
                self?.scanID = nil
                self?.isCancelling = false
            }
            do {
                try Task.checkCancellation()
                let snapshots = try await scanner(a, b) { [weak self] total in
                    Task { @MainActor [weak self] in
                        guard let self, self.scanID == id else { return }
                        self.progress = max(self.progress, total)
                    }
                }
                let report = try await DirectoryComparison.Report.compare(snapshots)
                let page = try await report.page(0, filter: .differences, query: "")
                guard let self, scanID == id, !Task.isCancelled else { return }
                self.report = report
                if filter == .differences && query.isEmpty { self.page = page }
                else { loadPage(0) }
            } catch {
                guard let self, scanID == id, !Task.isCancelled else { return }
                wasCancelled = error is CancellationError
                message = wasCancelled ? "已取消对比。" : error.localizedDescription
            }
        }
    }

    func cancel() {
        guard isRunning, !isCancelling else { return }
        scanID = nil
        isCancelling = true
        scanning?.cancel()
        wasCancelled = true
        message = "已取消对比。"
    }

    func clear() {
        cancel()
        resetReport()
        folders.removeAll()
    }

    func leave() {
        cancel()
    }

    func movePage(_ offset: Int) {
        guard !isFiltering, offset == -1 || offset == 1 else { return }
        let target = page.index + offset
        guard (0..<page.pages).contains(target) else { return }
        loadPage(target)
    }

    func clearFilters() {
        query = ""
        filter = .differences
    }

    private func resetReport() {
        report = nil
        wasCancelled = false
        message = nil
        progress = 0
        pageID = nil
        filtering?.cancel()
        filtering = nil
        page = .empty
        clearFilters()
    }

    private func loadPage(_ number: Int) {
        guard let report else { return }
        filtering?.cancel()
        let id = UUID()
        pageID = id
        page = .empty
        filtering = Task { [weak self, query, filter] in
            guard let page = try? await report.page(number, filter: filter, query: query),
                  !Task.isCancelled, let self, pageID == id else { return }
            self.page = page
            filtering = nil
        }
    }
}
