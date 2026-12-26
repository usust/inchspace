import AppKit
import Combine
import SwiftUI

/// SceneStorage accepts strings. Keep IDs opaque (paths can contain commas and newlines)
/// and restore the earlier single-value scene keys when a page reuses its old key.
protocol AppSelectionID: Hashable, Codable {
    init?(sceneValue: String)
}
extension String: AppSelectionID { init?(sceneValue: String) { self = sceneValue } }
extension UUID: AppSelectionID { init?(sceneValue: String) { self.init(uuidString: sceneValue) } }

final class SceneSelectionCache<ID: AppSelectionID> {
    private var lastRaw: String?
    private var ids = Set<ID>()

    func decode(_ raw: String) -> Set<ID> {
        if raw != lastRaw {
            lastRaw = raw
            if raw.isEmpty { ids = [] }
            else if let decoded = try? JSONDecoder().decode(Set<ID>.self, from: Data(raw.utf8)) { ids = decoded }
            else { ids = ID(sceneValue: raw).map { [$0] } ?? [] }
        }
        return ids
    }
}

@propertyWrapper struct SceneSelection<ID: AppSelectionID>: DynamicProperty {
    @State private var cache = SceneSelectionCache<ID>()
    @SceneStorage private var raw: String
    init(_ key: String) { _raw = SceneStorage(wrappedValue: "", key) }
    var wrappedValue: Set<ID> {
        get { cache.decode(raw) }
        nonmutating set {
            if let data = try? JSONEncoder().encode(newValue) { raw = String(decoding: data, as: UTF8.self) }
        }
    }
    var projectedValue: Binding<Set<ID>> { Binding(get: { wrappedValue }, set: { wrappedValue = $0 }) }
}

enum AppBatchConfirmation {
    static func message(names: [String], consequence: String) -> String {
        let preview = names.prefix(3).joined(separator: "、")
        return [names.count > 3 ? "\(preview) 等 \(names.count) 项" : preview, consequence].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

enum AppBatchOutcome: Equatable { case success, skipped(String), failed(String) }
struct AppBatchSkip: LocalizedError {
    var reason: String
    init(_ reason: String) { self.reason = reason }
    var errorDescription: String? { reason }
}

@MainActor final class AppBatchOperation<ID: Hashable>: ObservableObject {
    typealias GroupAction = @MainActor ([ID]) async throws -> [ID: AppBatchOutcome]
    @Published private(set) var running = false
    @Published private(set) var cancelling = false
    @Published private(set) var finished = 0
    @Published private(set) var total = 0
    @Published private(set) var title = ""
    @Published private(set) var result: String?
    private(set) var details: [String] = []
    private(set) var omittedDetails = 0
    private var retryAction: (() -> Void)?
    var canRetry: Bool { retryAction != nil }

    func cancel() { if running { cancelling = true } }
    func retry() { retryAction?() }
    /// Multi-step jobs can restart failed items at their preview step when the batch completes.
    func setRetryAction(_ action: @escaping () -> Void) {
        guard !running else { return }
        retryAction = action
    }
    func dismiss() { guard !running else { return }; result = nil; retryAction = nil; details = []; omittedDetails = 0 }

    private func recordDetail(_ reason: String) {
        if details.count < 500 { details.append(reason) }
        else { omittedDetails += 1 }
    }

    func run(ids: [ID], title: String, operation: @escaping @MainActor (ID) async throws -> Void,
             completion: @escaping @MainActor (Set<ID>) -> Void = { _ in }) {
        run(groups: ids.map { [$0] }, title: title, operation: { group in
            try await operation(group[0]); return [:]
        }, completion: completion)
    }

    func run(groups: [[ID]], title: String, operation: @escaping GroupAction,
             completion: @escaping @MainActor (Set<ID>) -> Void = { _ in }) {
        guard !running else { return }
        var seen = Set<ID>()
        let work = groups.map { $0.filter { seen.insert($0).inserted } }.filter { !$0.isEmpty }
        guard !work.isEmpty else { return }
        self.title = title
        total = seen.count
        finished = 0
        result = nil
        retryAction = nil
        details = []
        omittedDetails = 0
        cancelling = false
        running = true
        Task { @MainActor [self] in
            var succeeded = Set<ID>(), failedGroups: [[ID]] = []
            var skipped = 0, failed = 0
            for group in work {
                await Task.yield()
                if cancelling { break }
                let outcomes: [ID: AppBatchOutcome]
                do { outcomes = try await operation(group) }
                catch {
                    let outcome: AppBatchOutcome = error is AppBatchSkip ? .skipped(error.localizedDescription) : .failed(error.localizedDescription)
                    outcomes = Dictionary(uniqueKeysWithValues: group.map { ($0, outcome) })
                }
                var failures: [ID] = []
                for id in group {
                    switch outcomes[id] ?? .success {
                    case .success: succeeded.insert(id)
                    case .skipped(let reason): skipped += 1; recordDetail(reason)
                    case .failed(let reason): failed += 1; failures.append(id); recordDetail(reason)
                    }
                }
                if !failures.isEmpty { failedGroups.append(failures) }
                finished += group.count
            }
            let summary = ["成功 \(succeeded.count)", skipped > 0 ? "跳过 \(skipped)" : nil,
                           failed > 0 ? "失败 \(failed)" : nil, finished < total ? "未执行 \(total - finished)" : nil]
                .compactMap { $0 }.joined(separator: "，")
            if !failedGroups.isEmpty {
                let retryGroups = failedGroups
                retryAction = { [weak self] in self?.run(groups: retryGroups, title: title, operation: operation, completion: completion) }
            }
            running = false
            result = "\(title) · \(summary)"
            completion(succeeded)
            cancelling = false
            AccessibilityNotification.Announcement("\(title)，\(summary)").post()
        }
    }
}

struct AppBatchFeedback<ID: Hashable>: View {
    @ObservedObject var operation: AppBatchOperation<ID>
    var resultText: ((String) -> String)? = nil
    @State private var showsDetails = false
    var body: some View {
        if operation.running {
            HStack {
                Text(operation.title).lineLimit(1)
                ProgressView(value: Double(operation.finished), total: Double(max(1, operation.total))).frame(maxWidth: 160)
                Text("\(operation.finished)/\(operation.total)").monospacedDigit()
                Spacer()
                Button(operation.cancelling ? "正在取消…" : "取消", action: operation.cancel).disabled(operation.cancelling)
            }.padding(AppTokens.inlineGap).accessibilityElement(children: .contain)
        } else if let result = operation.result {
            HStack {
                Text(resultText?(result) ?? result).font(.callout)
                Spacer()
                if !operation.details.isEmpty {
                    Button("详情") { showsDetails.toggle() }
                        .popover(isPresented: $showsDetails) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                                    Text(operation.details.joined(separator: "\n")).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                    if operation.omittedDetails > 0 { Text("另有 \(operation.omittedDetails) 条未显示").foregroundStyle(.secondary) }
                                }.frame(maxWidth: .infinity, alignment: .leading).padding()
                            }.frame(width: 360, height: 180)
                        }
                }
                if operation.canRetry { Button("重试失败项", action: operation.retry) }
                Button("关闭结果", systemImage: "xmark", action: operation.dismiss).labelStyle(.iconOnly).help("关闭结果")
            }.padding(AppTokens.inlineGap)
        }
    }
}

struct AppBatchBar<Actions: View>: View {
    let count: Int
    var unit: String = "项"
    let clear: () -> Void
    @ViewBuilder let actions: () -> Actions
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Text("已选 \(count) \(unit)").font(.callout.weight(.semibold)).monospacedDigit()
                .padding(.horizontal, 9).padding(.vertical, 3).background(.quaternary, in: Capsule())
            Button("清除选择", systemImage: "xmark.circle", action: clear).labelStyle(.iconOnly).help("清除选择（⇧⌘A）")
            Spacer(minLength: 0)
            actions()
        }.padding(.horizontal, AppTokens.rowGap).padding(.vertical, 6).controlSize(.small)
        .background(.background).accessibilityElement(children: .contain)
        .transition((reduceMotion ? AnyTransition.opacity : .opacity.combined(with: .offset(y: 6))).animation(.easeOut(duration: 0.2)))
    }
}

struct AppSelectionCommands {
    let all: () -> Void
    let clear: () -> Void
    var actions: [AppCommand] = []
}

extension FocusedValues { @Entry var batchSelectionCommands: AppSelectionCommands? }

extension View {
    func appSelection<ID: Hashable>(_ selection: Binding<Set<ID>>, visible: [ID], ready: Bool = true, enabled: Bool = true, actions: [AppCommand] = []) -> some View {
        modifier(AppSelectionModifier(selection: selection, visible: visible, ready: ready, enabled: enabled, actions: actions))
    }
}

private struct AppSelectionModifier<ID: Hashable>: ViewModifier {
    @Binding var selection: Set<ID>
    let visible: [ID]
    let ready: Bool
    let enabled: Bool
    let actions: [AppCommand]
    func body(content: Content) -> some View {
        let commands = enabled ? AppSelectionCommands(all: { selection = Set(visible) }, clear: { selection = [] }, actions: actions) : nil
        return content.background { SelectionKeyScope(commands: commands).accessibilityHidden(true) }
            .onChange(of: visible, initial: true) { _, _ in reconcile() }
            .onChange(of: ready) { _, _ in reconcile() }
            .onChange(of: selection.count) { _, count in AccessibilityNotification.Announcement("已选择 \(count) 项").post() }
            .onKeyPress(.escape) { guard !selection.isEmpty else { return .ignored }; selection = []; return .handled }
            .focusedSceneValue(\.batchSelectionCommands, commands)
    }
    private func reconcile() {
        guard ready else { return }
        let remaining = selection.intersection(visible)
        if remaining != selection { selection = remaining }
    }
}

/// Native tables and the system Edit menu both claim Command-A. Resolve the
/// shortcut in the visible list before AppKit dispatches a competing command.
private struct SelectionKeyScope: NSViewRepresentable {
    @Environment(\.isEnabled) private var isEnabled
    let commands: AppSelectionCommands?

    final class ScopeView: NSView {
        var commands: AppSelectionCommands?
        private var monitor: Any?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let window, let commands, event.window === window, window.isKeyWindow,
                      window.attachedSheet == nil, !isHiddenOrHasHiddenAncestor,
                      event.charactersIgnoringModifiers?.lowercased() == "a",
                      !(window.firstResponder is NSTextView) else { return event }
                let modifiers = event.modifierFlags.intersection([.command, .shift, .control, .option])
                guard modifiers == .command || modifiers == [.command, .shift] else { return event }
                if let table = window.firstResponder as? NSTableView,
                   !convert(bounds, to: nil).intersects(table.convert(table.visibleRect, to: nil)) { return event }
                if modifiers.contains(.shift) { commands.clear() } else { commands.all() }
                return nil
            }
        }
    }

    func makeNSView(context: Context) -> ScopeView { ScopeView() }
    func updateNSView(_ nsView: ScopeView, context: Context) { nsView.commands = isEnabled ? commands : nil }
}

struct AppCopyButton: View {
    let title: String
    let text: () -> String
    @State private var copied = false
    @State private var failed = false
    @State private var generation = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    init(_ title: String, text: @escaping () -> String) { self.title = title; self.text = text }
    var body: some View {
        Button {
            let value = text()
            guard !value.isEmpty else { return }
            NSPasteboard.general.clearContents()
            if NSPasteboard.general.setString(value, forType: .string) {
                copied = true
                failed = false
                generation += 1
                AccessibilityNotification.Announcement("已复制").post()
            } else {
                copied = false
                failed = true
                generation += 1
                AccessibilityNotification.Announcement("复制失败，请重试").post()
            }
        } label: {
            Label(copied ? "已复制" : failed ? "复制失败" : title,
                  systemImage: copied ? "checkmark" : failed ? "exclamationmark.triangle" : "doc.on.doc")
                .symbolEffect(.bounce, options: .nonRepeating, value: reduceMotion ? 0 : generation)
        }.help(failed ? "复制失败，请重试" : title).task(id: generation) {
            guard copied || failed else { return }
            do {
                try await Task.sleep(for: .seconds(failed ? 2.5 : 1.2))
                copied = false
                failed = false
            } catch { }
        }
    }
}
