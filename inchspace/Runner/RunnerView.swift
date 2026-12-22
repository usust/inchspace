import SwiftUI

struct RunnerView: WorkspacePage {
    enum Page: String, CaseIterable, Identifiable {
        case dashboard
        case localServices

        var id: String { rawValue }
        var title: String {
            switch self {
            case .dashboard: "命令任务"
            case .localServices: "本机服务"
            }
        }
    }

    @ObservedObject var store: RunnerStore
    @SceneStorage("runner.page") private var page: Page = .dashboard
    @State private var taskEditor: RunnerTaskEditorRequest?
    @State private var logTaskID: UUID?
    @State private var revealedID: UUID?
    @State private var showsAddService = false
    @State private var showsHistory = false

    private var subtitle: String {
        switch page {
        case .dashboard:
            return store.statusSummary(for: store.tasks)
        case .localServices:
            let running = store.localServices.lazy.filter { $0.state == .running }.count
            return "\(store.localServices.count) 项服务 · \(running) 项运行中"
        }
    }

    var pageContent: some View {
        Group {
            switch page {
            case .dashboard:
                RunnerDashboardView(
                    store: store,
                    addTask: presentNewTaskEditor,
                    editTask: edit,
                    showLogs: { logTaskID = $0 },
                    revealedID: $revealedID
                )
            case .localServices:
                RunnerLocalServicesView(store: store, showsAddService: $showsAddService)
            }
        }
        .appWindowToolbar(.runner, subtitle: subtitle) { toolbarActions }
        .background { Color.clear.preference(key: WorkspaceEditorPresented.self, value: taskEditor != nil || showsAddService) }
        .onChange(of: store.requestedLogTaskID, initial: true) { _, id in
            guard let id else { return }
            store.requestedLogTaskID = nil
            guard store.tasks.contains(where: { $0.id == id }) else { return }
            page = .dashboard
            revealedID = id
            logTaskID = id
        }
        .onChange(of: page) { _, page in if page != .dashboard { revealedID = nil } }
        .onChange(of: ToolSettingsRequest.shared.action, initial: true) { _, action in
            guard action == .runnerHistory || action == .runnerDashboard else { return }
            ToolSettingsRequest.shared.action = nil
            page = .dashboard
            showsHistory = action == .runnerHistory
        }
        .sheet(isPresented: $showsHistory) { RunnerHistoryView(store: store) }
        .onChange(of: store.requestedLocalServiceID, initial: true) { _, id in
            if id != nil { page = .localServices }
        }
        .sheet(item: $store.requestedServiceLog) { presentation in
            ServiceTextLogView(title: presentation.title, text: presentation.text)
        }
        .appCommands {
            AppCommand(page == .dashboard ? "新建任务…" : "添加服务…", key: "n", action: newItem)
            if page == .localServices { AppCommand("刷新服务", key: "r") { Task { await store.refreshLocalServices() } } }
        }
        .sheet(item: $taskEditor) { request in
            RunnerTaskEditor(request: request, store: store).id(request.id)
        }
        .sheet(item: $logTaskID) { id in
            if let task = store.tasks.first(where: { $0.id == id }) {
                RunnerLogView(store: store, task: task)
            }
        }
        .alert(item: $store.presentedError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
        }
    }

    @ViewBuilder
    private var toolbarActions: some View {
        Picker("运行中心视图", selection: $page) {
            ForEach(Page.allCases) { item in Text(item.title).tag(item) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        .padding(.trailing, 4)
        .accessibilityIdentifier("runner.page")

        Button(page == .dashboard ? "新建任务" : "添加服务", systemImage: "plus") {
            newItem()
        }
        .appPrimaryToolbarAction()
        .help(page == .dashboard ? "新建命令任务" : "添加本机服务")
    }

    private func newItem() {
        if page == .dashboard { presentNewTaskEditor() } else { showsAddService = true }
    }

    private func edit(_ task: RunnerTask) {
        taskEditor = RunnerTaskEditorRequest(task: task)
    }

    private func presentNewTaskEditor(_ groupID: UUID? = nil) {
        taskEditor = RunnerTaskEditorRequest(task: nil, initialGroupID: groupID)
    }
}

extension UUID: @retroactive Identifiable {
    public var id: UUID { self }
}

#if DEBUG
struct RunnerView_Previews: PreviewProvider {
    static var previews: some View { RunnerView(store: RunnerStore()).frame(width: 980, height: 780) }
}
#endif
