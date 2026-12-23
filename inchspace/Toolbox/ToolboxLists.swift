import SwiftUI

@Observable final class ToolboxLists {
    enum Side: String { case a = "A", b = "B" }

    // String equality would hide changes to Unicode normalization from SwiftUI.
    private struct Drafts {
        var a = ""
        var b = ""
    }

    private var drafts = Drafts()
    private var work: (id: UUID, task: Task<Void, Never>)?
    private(set) var editorID = UUID()
    private(set) var showingResults = false
    private(set) var error: String?
    private(set) var output: ToolboxListOperation.Output?
    var operation: ToolboxListOperation = .onlyA {
        didSet {
            guard operation != oldValue else { return }
            let refresh = showingResults
            reset()
            if refresh { run() }
        }
    }

    var processing: Bool { work != nil }
    var canRun: Bool { !processing && (!drafts.a.isEmpty || !drafts.b.isEmpty) }

    func editorBinding(for side: Side) -> Binding<String> {
        let id = editorID
        return Binding(get: { side == .a ? self.drafts.a : self.drafts.b }, set: { value in
            guard self.editorID == id else { return }
            self.update(value, on: side)
        })
    }

    func paste(_ text: String?, into side: Side) {
        guard let text, !text.isEmpty else {
            edit()
            error = "列表 \(side.rawValue) 未更新，剪贴板中没有可粘贴的文本。"
            return
        }
        editorID = UUID()
        update(text, on: side)
    }

    private func update(_ value: String, on side: Side) {
        reset()
        showingResults = false
        do {
            try ToolboxListOperation.checkInput(value, side: side.rawValue)
            switch side {
            case .a: drafts.a = value
            case .b: drafts.b = value
            }
        } catch {
            editorID = UUID()
            self.error = error.localizedDescription
        }
    }

    func swap() {
        edit()
        drafts = Drafts(a: drafts.b, b: drafts.a)
    }

    func clear() {
        edit()
        drafts = Drafts()
    }

    func edit() {
        reset()
        editorID = UUID()
        showingResults = false
    }

    func cancel() {
        if processing { edit() }
    }

    private func reset() {
        work?.task.cancel()
        work = nil
        output = nil
        error = nil
    }

    @discardableResult
    func run() -> Task<Void, Never> {
        if let work { return work.task }
        guard canRun else { return Task {} }
        reset()
        let id = UUID()
        let task = Task { [drafts, operation] in
            defer {
                if work?.id == id {
                    work = nil
                    showingResults = output != nil
                }
            }
            do {
                let result = try await operation.apply(drafts.a, drafts.b)
                guard !Task.isCancelled, work?.id == id else { return }
                editorID = UUID()
                output = result
            } catch {
                guard !Task.isCancelled, work?.id == id else { return }
                self.error = error.localizedDescription
            }
        }
        work = (id, task)
        return task
    }
}
