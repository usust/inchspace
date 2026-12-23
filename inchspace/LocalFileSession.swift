import AppKit
import Observation
import UniformTypeIdentifiers

@MainActor protocol LocalFileChoosing: AnyObject {
    func chooseFile(in window: NSWindow, title: String, prompt: String, types: [UTType], completion: @escaping (URL?) -> Void)
    func cancel(_ sender: Any?)
}

extension NSOpenPanel: LocalFileChoosing {
    func chooseFile(in window: NSWindow, title: String, prompt: String, types: [UTType], completion: @escaping (URL?) -> Void) {
        self.title = title
        self.prompt = prompt
        allowedContentTypes = types
        canChooseDirectories = false
        canChooseFiles = true
        canCreateDirectories = false
        allowsMultipleSelection = false
        resolvesAliases = false
        beginSheetModal(for: window) { [weak self] response in
            completion(response == .OK ? self?.url : nil)
        }
    }
}

/// Each tool owns its own picker and at most one active scanner. The scanner
/// verifies the actual file type, independent of the panel's filename filter.
@MainActor @Observable final class LocalFileSession<Output: Sendable> {
    typealias Scanner = @Sendable (URL) async throws -> Output

    private let types: [UTType]
    private let scanner: Scanner
    private let describeError: (Error) -> String
    private var panel: (any LocalFileChoosing)?
    @ObservationIgnored private var worker: Task<Void, Never>?
    private(set) var isBusy = false
    private(set) var output: Output?
    private(set) var errorMessage: String?
    var isChoosing: Bool { panel != nil }

    init(types: [UTType], scanner: @escaping Scanner, describeError: @escaping (Error) -> String) {
        self.types = types
        self.scanner = scanner
        // Framework errors may contain file paths or private metadata.
        self.describeError = describeError
    }

    isolated deinit {
        worker?.cancel()
        panel?.cancel(nil)
    }

    func choose(title: String, prompt: String, in window: NSWindow? = nil,
                makePanel: @MainActor () -> any LocalFileChoosing = { NSOpenPanel() },
                beforePresenting: () -> Void = {}, onSelect: @escaping (URL) -> Void) {
        guard !isChoosing, !isBusy, let window = window ?? NSApp.keyWindow, window.attachedSheet == nil,
              window.sheetParent == nil, !(window is NSSavePanel) else { return }
        beforePresenting()
        let picker = makePanel()
        panel = picker
        picker.chooseFile(in: window, title: title, prompt: prompt, types: types) { [weak self, weak picker] url in
            guard let self, let picker, panel === picker else { return }
            panel = nil
            if let url { onSelect(url) }
        }
    }

    func load(_ url: URL) {
        clear()
        isBusy = true
        worker = Task { [weak self, scanner, previous = worker] in
            await previous?.value
            guard !Task.isCancelled else { return }
            do {
                let result = try await scanner(url)
                guard !Task.isCancelled else { return }
                self?.output = result
            } catch {
                guard !Task.isCancelled, let self else { return }
                if !(error is CancellationError) { errorMessage = describeError(error) }
            }
            self?.isBusy = false
            self?.worker = nil
        }
    }

    func clear() {
        let pending = panel
        panel = nil
        pending?.cancel(nil)
        // Keep the cancelled task until a replacement can await it. A framework
        // call may still be holding the previous file when clear() returns.
        worker?.cancel()
        isBusy = false
        output = nil
        errorMessage = nil
    }
}
