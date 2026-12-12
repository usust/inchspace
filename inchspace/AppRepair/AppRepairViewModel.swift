//
//  AppRepairViewModel.swift
//  inchspace
//

import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class AppRepairViewModel: ObservableObject {
    enum Phase: Equatable {
        case empty
        case inspecting
        case ready
        case repairing
        case repaired
    }

    @Published private(set) var phase: Phase = .empty
    @Published private(set) var report: AppRepairReport?
    @Published var presentedError: PresentedError?
    @Published private(set) var urls: [URL] = []
    @Published private(set) var reports: [URL: AppRepairReport] = [:]
    @Published private(set) var failures: [URL: String] = [:]
    private var repairedURLs: Set<URL> = []
    private var selectedURL: URL?
    private var bookmarks: [URL: Data] = [:]
    let inspection = AppBatchOperation<URL>()
    let repairBatch = AppBatchOperation<URL>()
    var working: Bool { phase == .inspecting || phase == .repairing || inspection.running || repairBatch.running }
    private let service = AppRepairService()

    func selectApplication() {
        let panel = NSOpenPanel()
        panel.title = "选择需要修复的应用"
        panel.prompt = "检测"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.begin { [weak self] response in
            guard response == .OK else { return }
            self?.inspect(panel.urls)
        }
    }

    func inspect(_ candidates: [URL]) {
        guard !working else { return }
        var seen = Set<URL>()
        let apps = candidates.filter { $0.pathExtension.lowercased() == "app" && seen.insert($0.standardizedFileURL).inserted }
        guard !apps.isEmpty else { present(AppRepairError.invalidApplication); return }
        repairBatch.dismiss()
        urls = apps; reports = [:]; failures = [:]; bookmarks = [:]; repairedURLs = []
        report = nil; selectedURL = nil; presentedError = nil; phase = .inspecting
        inspection.run(ids: apps, title: "检测应用", operation: { [weak self] url in
            guard let self else { throw CancellationError() }
            phase = .inspecting
            do {
                bookmarks[url] = try SecurityScopedBookmarkService.makeWritableBookmark(for: url)
                let service = self.service
                let report = try await performWithSecurityScopedAccess(to: url) { try service.inspect($0) }
                reports[url] = report
                failures[url] = nil
            } catch {
                failures[url] = error.localizedDescription
                throw SystemToolError(message: "\(url.lastPathComponent) · \(error.localizedDescription)")
            }
        }, completion: { [weak self] _ in
            guard let self else { return }
            if let url = selectedURL ?? urls.first(where: { self.reports[$0] != nil }) { showReport(for: url) }
            else { phase = .empty }
        })
    }

    func showReport(for url: URL) {
        guard !inspection.running, !repairBatch.running, phase != .repairing, let selected = reports[url] else { return }
        selectedURL = url
        report = selected
        phase = repairedURLs.contains(url) ? .repaired : .ready
    }

    func repair() {
        guard let selectedURL, !working, phase == .ready else { return }
        phase = .repairing
        Task { [weak self] in
            guard let self else { return }
            let service = self.service
            do {
                let repaired = try await performWithSecurityScopedAccess(to: selectedURL) { scopedURL in
                    try service.repair(scopedURL)
                }
                reports[selectedURL] = repaired
                repairedURLs.insert(selectedURL)
                self.report = repaired
                phase = .repaired
            } catch {
                phase = .ready
                present(error)
            }
        }
    }

    func repair(_ urls: [URL], completion: @escaping (Set<URL>) -> Void) {
        guard !working else { return }
        let service = service
        repairBatch.run(ids: urls, title: "移除下载隔离属性", operation: { [weak self] url in
            guard let self, self.reports[url] != nil else { throw AppBatchSkip("未检测该应用") }
            phase = .repairing
            do {
                let updated = try await performWithSecurityScopedAccess(to: url) { scoped in
                    try AppRepairBatch.reviewAndRepair(scoped, inspect: service.inspect, repair: service.repair)
                }
                reports[url] = updated
                repairedURLs.insert(url)
            } catch let skipped as AppBatchSkip { throw skipped }
            catch { throw SystemToolError(message: "\(url.lastPathComponent) · \(error.localizedDescription)") }
        }, completion: { [weak self] succeeded in
            guard let self else { return }
            phase = .ready
            if let selectedURL { showReport(for: selectedURL) }
            completion(succeeded)
        })
    }

    func openApplication() {
        guard let url = report?.url else { return }
        Task {
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    NSWorkspace.shared.openApplication(
                        at: url,
                        configuration: NSWorkspace.OpenConfiguration()
                    ) { _, error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume(returning: ()) }
                    }
                }
            } catch {
                present(error)
            }
        }
    }

    func reset() {
        report = nil
        urls = []; reports = [:]; failures = [:]; bookmarks = [:]; repairedURLs = []; selectedURL = nil
        inspection.dismiss()
        repairBatch.dismiss()
        phase = .empty
    }

    private func performWithSecurityScopedAccess<T: Sendable>(
        to fallbackURL: URL,
        operation: @escaping @Sendable (URL) throws -> T
    ) async throws -> T {
        let url = try bookmarks[fallbackURL].map(SecurityScopedBookmarkService.resolve) ?? fallbackURL
        let didStart = url.startAccessingSecurityScopedResource()
        defer { if didStart { url.stopAccessingSecurityScopedResource() } }
        return try await Task.detached { try operation(url) }.value
    }

    private func present(_ error: Error) {
        presentedError = PresentedError(title: "无法完成操作", message: error.localizedDescription)
    }
}

nonisolated enum AppRepairBatch {
    static func reviewAndRepair(_ url: URL, inspect: (URL) throws -> AppRepairReport,
                                repair: (URL) throws -> AppRepairReport) throws -> AppRepairReport {
        let current = try inspect(url)
        guard current.hasQuarantine else { throw AppBatchSkip("\(current.displayName) · 没有下载隔离属性") }
        guard current.structureIsValid else {
            throw AppBatchSkip("\(current.displayName) · 应用结构不完整，请查看检测报告")
        }
        return try repair(url)
    }
}
