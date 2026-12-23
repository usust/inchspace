import SwiftUI

@Observable final class ToolboxComparison {
    enum Side { case original, revised }

    // Observe the pair without String's canonical-equivalence check. A change in
    // Unicode normalization alone must update the editor and the UTF-8 comparison.
    nonisolated private struct Drafts: Sendable {
        var original = ""
        var revised = ""

        @concurrent func compare() async throws -> RemoteTextDifference {
            try Task.checkCancellation()
            return try await RemoteTextDifference.compare(remote: Data(original.utf8), local: Data(revised.utf8))
        }
    }

    private var drafts = Drafts()
    private var operation: (id: UUID, task: Task<Void, Never>)?
    private(set) var editorID = UUID()
    private(set) var error: String?
    private(set) var difference: RemoteTextDifference?
    private(set) var current = 0

    var original: String { drafts.original }
    var revised: String { drafts.revised }
    var processing: Bool { operation != nil }
    var canCompare: Bool { !processing && (!original.isEmpty || !revised.isEmpty) }
    var canMovePrevious: Bool { current > 0 }
    var canMoveNext: Bool { current + 1 < (difference?.hunks.count ?? 0) }
    var target: Int? {
        guard let hunks = difference?.hunks, hunks.indices.contains(current) else { return nil }
        return hunks[current]
    }

    func move(by offset: Int) {
        guard let hunks = difference?.hunks, offset >= -current, offset < hunks.count - current else { return }
        current += offset
    }

    func editorBinding(for side: Side) -> Binding<String> {
        let id = editorID
        return Binding(get: { side == .original ? self.original : self.revised }, set: { text in
            guard self.editorID == id else { return }
            self.update(text, on: side)
        })
    }

    private func update(_ text: String, on side: Side) {
        reset()
        guard text.utf8.count <= DeveloperToolbox.inputLimit else {
            // A native paste has already changed the text view. Rebuild it from the last valid draft.
            editorID = UUID()
            error = DeveloperToolbox.ConversionError.tooLarge.localizedDescription
            return
        }
        switch side {
        case .original: drafts.original = text
        case .revised: drafts.revised = text
        }
    }

    func paste(_ text: String?, into side: Side) {
        guard let text, !text.isEmpty else {
            error = "剪贴板中没有可粘贴的文本。"
            return
        }
        editorID = UUID()
        update(text, on: side)
    }

    func swap() {
        edit()
        drafts = Drafts(original: revised, revised: original)
    }

    func clear() {
        edit()
        drafts = Drafts()
    }

    func edit() {
        reset()
        editorID = UUID()
    }

    func cancel() {
        operation?.task.cancel()
        operation = nil
    }

    private func reset() {
        cancel()
        difference = nil
        current = 0
        error = nil
    }

    @discardableResult
    func compare() -> Task<Void, Never> {
        if let operation { return operation.task }
        guard canCompare else { return Task {} }
        reset()
        let id = UUID()
        let work = Task { [drafts] in
            // Cancellation can race with a new comparison or come from the returned task itself.
            defer { if operation?.id == id { operation = nil } }
            do {
                let result = try await drafts.compare()
                guard !Task.isCancelled else { return }
                editorID = UUID()
                difference = result
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
        operation = (id, work)
        return work
    }
}
