import SwiftUI

/// A single URL audit sheet. Neither address is shared with the URL encoder.
@MainActor @Observable final class ToolboxURLQueryModel {
    typealias Audit = ToolboxURLParameterAudit
    typealias Engine = @Sendable (String, String?, Bool) async throws -> Audit.Report

    // A pair avoids String's canonical-equivalence comparison in Observation.
    // Editing only the Unicode normalization still invalidates the audit.
    private struct Drafts {
        var a = ""
        var b = ""
    }

    private let engine: Engine
    private var drafts = Drafts()
    private var formMode = false
    private var closed = false
    private var worker: Task<Void, Never>?
    private(set) var revision = UUID()
    private(set) var editorID = UUID()
    private(set) var report: Audit.Report?
    private(set) var error: String?
    private(set) var selectedID: Int?
    private(set) var revealedID: Int?

    init(engine: @escaping Engine = { try await Audit.compare($0, $1, form: $2) }) {
        self.engine = engine
    }

    isolated deinit { worker?.cancel() }

    var a: String { drafts.a }
    var b: String { drafts.b }
    var aBinding: Binding<String> { binding(.a) }
    var bBinding: Binding<String> { binding(.b) }
    var processing: Bool { worker != nil }
    var canCompare: Bool { !closed && !processing && report == nil && !a.isEmpty }
    var isRevealed: Bool { revealedID != nil }
    var form: Bool {
        get { formMode }
        set {
            guard !closed, formMode != newValue else { return }
            edit()
            formMode = newValue
        }
    }

    private func binding(_ side: Audit.Side) -> Binding<String> {
        let id = editorID
        return Binding(get: { side == .a ? self.a : self.b }, set: { text in
            guard !self.closed, self.editorID == id,
                  !text.utf8.elementsEqual((side == .a ? self.a : self.b).utf8) else { return }
            self.invalidate()
            guard text.utf8.count <= Audit.inputByteLimit else {
                // Rebuild the native editors with both previous drafts intact. In
                // particular, rejecting B must not silently turn this into A only.
                self.editorID = UUID()
                self.error = "\(side.rawValue) 侧超过 32 KiB，已保留修改前的内容。"
                return
            }
            if side == .a { self.drafts.a = text } else { self.drafts.b = text }
        })
    }

    @discardableResult
    func compare() -> Task<Void, Never> {
        if let worker { return worker }
        guard canCompare else { return Task {} }
        invalidate()
        let request = revision
        let task = Task { [weak self, a, b, form, engine] in
            defer { if self?.revision == request { self?.worker = nil } }
            do {
                try Task.checkCancellation()
                let report = try await engine(a, b.isEmpty ? nil : b, form)
                guard !Task.isCancelled, let self, revision == request else { return }
                editorID = UUID()
                self.report = report
                selectedID = report.rows.first?.id
            } catch {
                guard !Task.isCancelled, self?.revision == request, !(error is CancellationError) else { return }
                self?.error = (error as? Audit.Failure)?.errorDescription ?? "核对未完成，请检查输入后重试。"
            }
        }
        worker = task
        return task
    }

    // Row numbers are reused on each run. A late action from the previous list
    // must never select or reveal the corresponding row in a new report.
    func select(_ id: Int, reportID: UUID) {
        guard let report, report.id == reportID, id != selectedID,
              report.rows.contains(where: { $0.id == id }) else { return }
        hideValues()
        selectedID = id
    }

    func toggleReveal(_ id: Int, reportID: UUID) {
        guard let report, report.id == reportID, id == selectedID,
              let row = report.rows.first(where: { $0.id == id }),
              row.a?.value?.isEmpty == false || row.b?.value?.isEmpty == false else { return }
        revealedID = revealedID == id ? nil : id
    }

    func hideValues() { revealedID = nil }

    func displayValue(_ side: Audit.Side, for rowID: Int, reportID: UUID) -> String? {
        guard let report, report.id == reportID, selectedID == rowID, revealedID == rowID,
              let row = report.rows.first(where: { $0.id == rowID }),
              let value = (side == .a ? row.a : row.b)?.value else { return nil }
        return Audit.display(value)
    }

    private func invalidate() {
        revision = UUID()
        worker?.cancel()
        worker = nil
        hideValues()
        selectedID = nil
        report = nil
        error = nil
    }

    func cancel() {
        if processing { edit() }
    }

    func edit() {
        invalidate()
        editorID = UUID()
    }

    func clear() {
        edit()
        drafts = Drafts()
        formMode = false
    }

    func leave() {
        closed = true
        clear()
    }
}
