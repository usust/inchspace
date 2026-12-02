//
//  ContentView.swift
//  inchspace
//
//  Created by lyu on 8/3/26.
//
//  主窗口的路由与工具间的会话交接。

import Combine
import SwiftUI

struct ContentView: View {
    @ObservedObject private var updateManager: UpdateManager
    @StateObject private var repository: LaunchpadRepository
    @StateObject private var runnerStore: RunnerStore
    @StateObject private var xenStore = XenStore()
    @StateObject private var serverManager: ServerManager
    @StateObject private var terminalManager: TerminalManager
    @StateObject private var remoteFileModel: RemoteFileViewModel
    @StateObject private var fileSyncStore = FileSyncStore()
    @StateObject private var pythonEnvironmentStore = PythonEnvironmentStore()
    @StateObject private var archiveModel = ArchiveViewModel.shared
    private let environmentService: EnvironmentVariableService
    @State private var selection: SidebarDestination? = .overview
    @State private var settingsTab: SettingsTab = .general
    @Environment(\.scenePhase) private var scenePhase

    init(updateManager: UpdateManager) {
        self.updateManager = updateManager
        environmentService = EnvironmentVariableService()
        _repository = StateObject(wrappedValue: LaunchpadRepository())
        _runnerStore = StateObject(wrappedValue: RunnerStore())
        _serverManager = StateObject(wrappedValue: ServerManager())
        _terminalManager = StateObject(wrappedValue: TerminalManager())
        _remoteFileModel = StateObject(wrappedValue: RemoteFileViewModel())
    }

    var body: some View {
        AppNavigationShell(selection: $selection) {
            detailView
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceOpenSettings)) { notification in
            if let rawValue = notification.userInfo?["tab"] as? String,
               let requestedTab = SettingsTab(rawValue: rawValue) {
                settingsTab = requestedTab
            }
            selection = .settings
        }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceSelectTerminal)) { _ in
            selection = .terminal
        }
        .onAppear { configureTerminalIntegration() }
        .task { fileSyncStore.start(manager: serverManager) }
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceCreateFileSync)) { notification in
            fileSyncStore.requestedServerID = notification.object as? UUID
            fileSyncStore.showsEditor = true
            selection = .fileSync
        }
        .task { await runnerStore.bootstrap() }
        .task { await xenStore.restoreConnections() }
        .task { _ = environmentService.reloadEnvironment() }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase != .active { repository.saveImmediately() }
        }
    }

    @ViewBuilder
    private var detailView: some View {
        let destination = selection ?? .overview
        switch destination {
        case .overview:
            WorkspaceOverview(repository: repository, runner: runnerStore, servers: serverManager, sync: fileSyncStore)
        case .catalog:
            ToolCatalogView()
        case .workspace:
            WorkbenchView(repository: repository)
        case .appRepair:
            AppRepairView()
        case .appLanguage:
            AppLanguageView()
        case .autoArchive:
            ArchiveView(model: archiveModel, aiSettings: terminalManager.aiSettings)
        case .runner:
            RunnerView(store: runnerStore)
        case .pythonEnvironments:
            PythonEnvironmentView(store: pythonEnvironmentStore, terminalManager: terminalManager)
        case .servers:
            ServerManagerView(manager: serverManager, xenStore: xenStore)
        case .remoteFiles:
            RemoteFileView(model: remoteFileModel, serverManager: serverManager)
        case .fileSync:
            FileSyncView(store: fileSyncStore, manager: serverManager)
        case .environmentVariables:
            EnvironmentVariableView(service: environmentService, terminalManager: terminalManager)
        case .terminal:
            TerminalView(manager: terminalManager, serverManager: serverManager)
        case .sleepConfiguration:
            SleepConfigurationView()
        case .portManager:
            PortManagerView()
        case .developer:
            HostsView()
        case .settings:
            SettingsView(repository: repository, updateManager: updateManager, terminalManager: terminalManager, selectedCategory: $settingsTab)
        }
    }

    private func configureTerminalIntegration() {
        serverManager.terminalConnectionHandler = { [weak terminalManager, weak serverManager] server in
            guard let terminalManager, let serverManager else { return }
            let jumpHost = server.jumpHostID.flatMap { id in
                serverManager.servers.first { $0.id == id }
            }
            terminalManager.openRemoteSession(
                server: server,
                credential: serverManager.credential(for: server),
                jumpHost: jumpHost
            )
            serverManager.recordTerminalConnection(server)
            NotificationCenter.default.post(name: .inchspaceSelectTerminal, object: server.id)
        }
    }
}

extension Notification.Name {
    static let inchspaceSelectTerminal = Notification.Name("inchspace.selectTerminal")
}

#if DEBUG
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(updateManager: UpdateManager())
            .environmentObject(AppVisibilityController.shared)
    }
}
#endif
