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
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var repository: LaunchpadRepository
    @StateObject private var runnerStore = RunnerStore()
    @StateObject private var xenStore = XenStore()
    @StateObject private var serverManager = ServerManager()
    @ObservedObject var terminalManager: TerminalManager
    let aiChat: AIChatStore
    @StateObject private var remoteFileModel = RemoteFileViewModel()
    @StateObject private var fileSyncStore = FileSyncStore()
    @StateObject private var pythonEnvironmentStore = PythonEnvironmentStore()
    @StateObject private var archiveModel = ArchiveViewModel.shared
    @State private var environmentService = EnvironmentVariableService()
    @State private var pageCounts = AIChatPageCounts()
    @AppStorage("navigation.destination") private var destination: SidebarDestination = .overview
    @AppStorage("settings.category") private var settingsTab: SettingsTab = .general
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        AppNavigationShell(selection: $destination, detail: detailView)
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceOpenSettings)) { notification in
                if let rawValue = notification.userInfo?["tab"] as? String,
                   let requestedTab = SettingsTab(rawValue: rawValue) {
                    settingsTab = requestedTab
                }
                openSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceSelectTerminal)) { notification in
                if let directory = notification.object as? URL { terminalManager.openLocalSession(directory: directory.path) }
            }
            .onAppear {
                configureTerminalIntegration()
                aiChat.toolExecutor = AIChatToolExecutor(
                    runner: runnerStore, servers: serverManager, terminal: terminalManager, python: pythonEnvironmentStore,
                    sync: AIChatSyncTools(store: fileSyncStore, servers: serverManager),
                    archive: AIChatArchiveTools(model: archiveModel),
                    developer: AIChatDeveloperTools(environment: environmentService),
                    remote: AIChatRemoteTools(model: remoteFileModel), system: AIChatSystemTools(xen: xenStore),
                    workspace: AIChatWorkspaceTools(library: repository.configurationSnapshot, counts: pageCounts),
                    showSyncEditor: { [fileSyncStore] id in
                        guard !fileSyncStore.showsEditor, fileSyncStore.pendingTrust == nil else { return false }
                        NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: id)
                        return true
                    })
            }
            .onDisappear { remoteFileModel.disconnect() }
            .task { fileSyncStore.start(manager: serverManager) }
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceCreateFileSync)) { notification in
                let request = notification.object as? FileSyncDraftRequest
                fileSyncStore.requestedServerID = request?.serverID ?? notification.object as? UUID
                fileSyncStore.requestedRemotePath = request?.remotePath ?? ""
                fileSyncStore.showsEditor = true
            }
            .task { await runnerStore.bootstrap() }
            .task { await xenStore.restoreConnections() }
            .task { _ = environmentService.reloadEnvironment() }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase != .active { repository.saveImmediately() }
            }
    }

    @ViewBuilder
    private func detailView(_ destination: SidebarDestination) -> some View {
        switch destination {
        case .overview:
            WorkspaceOverview(runner: runnerStore, servers: serverManager, sync: fileSyncStore)
        case .workspace:
            WorkbenchView(repository: repository)
        case .aiChat:
            AIChatView(store: aiChat, settings: terminalManager.aiSettings)
        case .appRepair:
            AppRepairView(onInspection: { checked, warnings, failed in
                pageCounts.inspections = (checked, warnings, failed)
            })
        case .appLanguage:
            AppLanguageView()
        case .autoArchive:
            ArchiveView(model: archiveModel, aiSettings: terminalManager.aiSettings)
        case .archiveCleaner:
            ArchiveCleanerView()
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
        case .codexChats:
            CodexChatsView(onCounts: { total, archived in pageCounts.codex = (total, archived) })
        case .terminal:
            TerminalView(manager: terminalManager, serverManager: serverManager)
        case .sleepConfiguration:
            SleepConfigurationView()
        case .portManager:
            PortManagerView()
        case .hotspot:
            HotspotAssistantView()
        case .screenTranslation:
            ScreenTranslationView()
        case .developer:
            HostsView()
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
        ContentView(repository: LaunchpadRepository(), terminalManager: TerminalManager(), aiChat: AIChatStore())
            .environmentObject(AppVisibilityController.shared)
    }
}
#endif
