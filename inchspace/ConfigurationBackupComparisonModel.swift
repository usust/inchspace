import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor @Observable final class ConfigurationBackupComparisonModel {
    typealias Comparison = ConfigurationBackupComparison
    typealias Reader = @Sendable (URL) async throws -> Data
    enum Side: String, CaseIterable { case a = "A", b = "B" }

    private struct Selection {
        let snapshot: Comparison.Snapshot
        let number: Int
    }
    private let reader: Reader
    private var selections: [Side: Selection] = [:]
    private var selectionCount = 0
    private var panel: NSOpenPanel?
    private var worker: Task<Void, Never>?
    private(set) var loadingSide: Side?
    private(set) var report: Comparison.Report?
    private(set) var errorMessage: String?

    init(reader: @escaping Reader = { try await ConfigurationBackupComparisonModel.readLocal($0) }) {
        self.reader = reader
    }

    isolated deinit {
        panel?.cancel(nil)
        worker?.cancel()
    }

    @concurrent private static func readLocal(_ url: URL) async throws -> Data {
        try LocalFileSnapshot.read(url, maximumSize: ConfigurationBackup.maximumFileSize)
    }

    var isBusy: Bool { worker != nil }
    var isChoosing: Bool { panel != nil }
    var canCompare: Bool { !isBusy && !isChoosing && selections.count == 2 }

    func snapshot(_ side: Side) -> Comparison.Snapshot? { selections[side]?.snapshot }
    func selectionNumber(_ side: Side) -> Int? { selections[side]?.number }

    func choose(_ side: Side) {
        guard !isBusy, !isChoosing, let window = NSApp.keyWindow,
              window.attachedSheet == nil, !(window is NSSavePanel) else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.inchspaceBackup]
        picker.title = "选择备份 \(side.rawValue)"
        picker.prompt = "选择"
        picker.canChooseDirectories = false
        picker.canChooseFiles = true
        picker.allowsMultipleSelection = false
        picker.canCreateDirectories = false
        picker.resolvesAliases = false
        panel = picker
        picker.beginSheetModal(for: window) { [weak self, weak picker] response in
            guard let self, let picker, panel === picker else { return }
            panel = nil
            if response == .OK, let url = picker.url { load(url, for: side) }
        }
    }

    func load(_ url: URL, for side: Side) {
        cancel()
        report = nil
        selections[side] = nil
        errorMessage = nil
        loadingSide = side
        worker = Task { [weak self, reader] in
            do {
                try Task.checkCancellation()
                let bytes = try await reader(url)
                try Task.checkCancellation()
                // Decode one document at a time using the same schema checks as import.
                // Keep neither the file URL nor the decoded launch targets in the view.
                let snapshot = try await ConfigurationBackup.comparisonSnapshot(from: bytes)
                guard let self, !Task.isCancelled else { return }
                selectionCount += 1
                selections[side] = Selection(snapshot: snapshot, number: selectionCount)
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorMessage = Self.readFailure(error, side: side)
            }
            self?.loadingSide = nil
            self?.worker = nil
        }
    }

    private static func readFailure(_ error: Error, side: Side) -> String {
        let prefix = "备份 \(side.rawValue) · "
        switch error as? LocalFileSnapshot.Failure {
        case .oversized: return prefix + "文件超过 10 MiB，请选择较小的备份。"
        case .changed: return prefix + "读取期间文件发生变化，请重新选择。"
        case .localFile: return prefix + "请选择已下载到本机的普通备份文件，不支持符号链接。"
        case .read: return prefix + "无法读取文件，请检查位置和权限。"
        case nil: return prefix + "无法读取有效配置，请检查备份格式和版本。"
        }
    }

    func compare() {
        guard canCompare, let a = snapshot(.a), let b = snapshot(.b) else { return }
        errorMessage = nil
        report = nil
        worker = Task { [weak self] in
            do {
                let result = try await Comparison.compare(a, b)
                guard !Task.isCancelled else { return }
                self?.report = result
            } catch {
                guard !Task.isCancelled else { return }
                self?.errorMessage = "无法对比备份，请重新选择。"
            }
            self?.worker = nil
        }
    }

    func swap() {
        guard canCompare, let a = selections[.a], let b = selections[.b] else { return }
        report = nil
        selections = [.a: b, .b: a]
    }

    func cancel() {
        let pending = panel
        panel = nil
        pending?.cancel(nil)
        worker?.cancel()
        worker = nil
        loadingSide = nil
    }

    func clear() {
        cancel()
        selections.removeAll()
        selectionCount = 0
        report = nil
        errorMessage = nil
    }

    func leave() { clear() }
}
