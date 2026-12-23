import SwiftUI

/// A single presentation owns its draft. Opening the sheet never imports the
/// timestamp converter's fields or changes its choice of unit.
@MainActor @Observable final class ToolboxTimeIntervalsSession {
    typealias Intervals = ToolboxTimeIntervals
    typealias Analyzer = @Sendable (String, Intervals.Format) async throws -> Intervals.Report

    // Keep edits that change only Unicode normalization observable.
    private struct Draft {
        var text = ""
        var format = Intervals.Format.seconds
    }

    private let analyzer: Analyzer
    private var draft = Draft()
    private var operation: (id: UUID, task: Task<Void, Never>)?
    private var closed = false
    private(set) var editorID = UUID()
    private(set) var report: Intervals.Report?
    private(set) var error: String?

    init(analyzer: @escaping Analyzer = { try await Intervals.analyze($0, format: $1) }) {
        self.analyzer = analyzer
    }

    isolated deinit { operation?.task.cancel() }

    var isAnalyzing: Bool { operation != nil }
    var canAnalyze: Bool { !closed && !isAnalyzing && report == nil && !input.isEmpty }

    var input: String {
        get { draft.text }
        set {
            guard !closed, !newValue.utf8.elementsEqual(draft.text.utf8) else { return }
            guard newValue.utf8.count <= Intervals.byteLimit else {
                // NSTextView already accepted this edit. Recreate it from the
                // intact draft rather than analyzing a silently truncated paste.
                edit()
                error = "输入超过 256 KiB，已保留修改前的内容。请拆分后核对。"
                return
            }
            invalidate()
            draft.text = newValue
        }
    }

    var inputBinding: Binding<String> {
        let id = editorID
        return Binding(get: { self.input }, set: { value in
            if self.editorID == id { self.input = value }
        })
    }

    var format: Intervals.Format {
        get { draft.format }
        set {
            guard !closed, newValue != draft.format else { return }
            edit()
            draft.format = newValue
        }
    }

    @discardableResult
    func analyze() -> Task<Void, Never> {
        if let operation { return operation.task }
        guard canAnalyze else { return Task {} }
        error = nil
        let id = UUID()
        let task = Task { [weak self, input, format, analyzer] in
            defer { if self?.operation?.id == id { self?.operation = nil } }
            do {
                try Task.checkCancellation()
                let report = try await analyzer(input, format)
                guard !Task.isCancelled, let self, operation?.id == id else { return }
                editorID = UUID()
                self.report = report
            } catch {
                guard !Task.isCancelled, self?.operation?.id == id, !(error is CancellationError) else { return }
                self?.error = (error as? Intervals.Failure)?.errorDescription ?? "核对未完成，请检查输入后重试。"
            }
        }
        operation = (id, task)
        return task
    }

    private func invalidate() {
        operation?.task.cancel()
        operation = nil
        report = nil
        error = nil
    }

    func cancel() {
        if isAnalyzing { edit() }
    }

    func edit() {
        invalidate()
        editorID = UUID()
    }

    func reset() {
        edit()
        draft = Draft()
    }

    func leave() {
        closed = true
        reset()
    }
}
