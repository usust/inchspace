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
    @ObservedObject var runnerStore: RunnerStore
    @ObservedObject var xenStore: XenStore
    @ObservedObject var serverManager: ServerManager
    @State private var quickConnectHost: String?
    @ObservedObject var terminalManager: TerminalManager
    let aiChat: AIChatStore
    @ObservedObject var remoteFiles: RemoteFileWorkspace
    @ObservedObject var fileSyncStore: FileSyncStore
    @ObservedObject var pythonEnvironmentStore: PythonEnvironmentStore
    @ObservedObject var projects: ProjectStore
    @State private var toolbox = DeveloperToolbox()
    @State private var directoryComparison = DirectoryComparisonModel()
    @State private var pdfPageSizes = PDFPageSizesModel()
    @State private var fileEncoding = FileEncodingModel()
    @State private var qrCodeReader = QRCodeReaderModel()
    @State private var imageMetadata = ImageMetadataModel()
    @State private var workdays = WorkdaysModel()
    @State private var transferEstimate = TransferEstimateModel()
    @State private var askAIPreparation: Task<Void, Never>?
    @StateObject private var archiveModel = ArchiveViewModel.shared
    @State private var cleaningQueue = ArchiveCleaningQueue()
    @StateObject private var repairModel = AppRepairViewModel()
    let environmentService: EnvironmentVariableService
    @State private var radixCalculator = RadixCalculator()
    let pageCounts: AIChatPageCounts
    var updateManager: UpdateManager? = nil
    @AppStorage("navigation.destination") private var destination: SidebarDestination = .overview
    @AppStorage("settings.category") private var settingsTab: SettingsTab = .general
    @Environment(\.scenePhase) private var scenePhase

    private var sources: WorkspaceSources {
        WorkspaceSources(runner: runnerStore, servers: serverManager, sync: fileSyncStore,
                         launchpad: repository, remote: remoteFiles, chat: aiChat,
                         extras: projects.extras(python: pythonEnvironmentStore, chat: aiChat), toolbox: toolbox)
    }

    var body: some View {
        AppNavigationShell(selection: $destination, sources: sources, detail: detailView)
            .environment(\.workspaceProjects, projects)
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceOpenSettings)) { notification in
                if let rawValue = notification.userInfo?["tab"] as? String,
                   let requestedTab = SettingsTab(rawValue: rawValue) {
                    settingsTab = requestedTab
                }
                openSettings()
            }
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceSelectTerminal)) { notification in
                let directory = notification.object as? URL
                WorkspaceRoute.request(.terminal) { [terminalManager] in
                    if let directory { terminalManager.openLocalSession(directory: directory.path) }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceAskAI)) { notification in
                guard let destination = notification.object as? SidebarDestination else { return }
                let prompt = FeatureContextPrompt.initial(for: destination)
                askAIPreparation?.cancel()
                WorkspaceRoute.request(.aiChat) { [aiChat, terminalManager] in
                    askAIPreparation = Task {
                        let prepared = await aiChat.preparePetDraft(prompt, settings: terminalManager.aiSettings)
                        guard !Task.isCancelled else { return }
                        if !prepared, aiChat.startError == nil {
                            aiChat.notice = "未能从当前功能准备提问草稿，请重试。"
                        }
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .petRequest)) { _ in handlePetRequest() }
            .sheet(isPresented: Binding(get: { quickConnectHost != nil }, set: { if !$0 { quickConnectHost = nil } })) {
                DashboardQuickConnectView(manager: serverManager, host: quickConnectHost ?? "")
            }
            .onAppear {
                AppVisibilityController.shared.workspaceSources = sources
                PetAlertSink.shared.repository = repository
                configureTerminalIntegration()
                PetTaskSources.shared.attach(servers: serverManager, files: remoteFiles.active, chat: aiChat)
                handlePetRequest()
                // Replies in flight verify the identity of this executor on every event.
                guard aiChat.toolExecutor == nil else { return }
                let preferences = AIChatPreferenceFields.make(repository: repository, terminal: terminalManager,
                                                               visibility: .shared, updates: updateManager)
                let resources = AIChatResourceFields.make(runner: runnerStore, servers: serverManager, python: pythonEnvironmentStore,
                                                         sync: fileSyncStore, archive: archiveModel, projects: projects, repository: repository)
                aiChat.configuration = AIChatConfiguration(preferences + resources + AIChatModelFields.make(settings: terminalManager.aiSettings))
                aiChat.toolExecutor = AIChatToolExecutor(
                    runner: runnerStore, servers: serverManager, terminal: terminalManager, python: pythonEnvironmentStore,
                    sync: AIChatSyncTools(store: fileSyncStore, servers: serverManager),
                    archive: AIChatArchiveTools(model: archiveModel),
                    developer: AIChatDeveloperTools(environment: environmentService),
                    remote: AIChatRemoteTools(model: remoteFiles), system: AIChatSystemTools(xen: xenStore),
                    workspace: AIChatWorkspaceTools(library: repository.configurationSnapshot, counts: pageCounts),
                    showSyncEditor: { [fileSyncStore] id in
                        guard !fileSyncStore.showsEditor, fileSyncStore.pendingTrust == nil else { return false }
                        NotificationCenter.default.post(name: .inchspaceCreateFileSync, object: id)
                        return true
                    })
            }
            .onChange(of: remoteFiles.active.id) { _, _ in
                PetTaskSources.shared.attach(servers: serverManager, files: remoteFiles.active, chat: aiChat)
            }
            .onReceive(NotificationCenter.default.publisher(for: .inchspaceCreateFileSync)) { notification in
                let request = notification.object as? FileSyncDraftRequest
                let serverID = request?.serverID ?? notification.object as? UUID
                WorkspaceRoute.request(.fileSync) { [fileSyncStore] in
                    guard !fileSyncStore.showsEditor, fileSyncStore.pendingTrust == nil else { return }
                    fileSyncStore.requestedServerID = serverID
                    fileSyncStore.requestedRemotePath = request?.remotePath ?? ""
                    fileSyncStore.showsEditor = true
                }
            }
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
        case .projects:
            ProjectWorkspaceView(store: projects, launchpad: repository, servers: serverManager,
                                 runner: runnerStore, sync: fileSyncStore, python: pythonEnvironmentStore,
                                 chat: aiChat, settings: terminalManager.aiSettings)
        case .toolbox:
            DeveloperToolboxView(model: toolbox)
        case .aiChat:
            AIChatView(store: aiChat, settings: terminalManager.aiSettings, bitwarden: .shared)
        case .bitwarden:
            BitwardenView(store: .shared)
        case .appRepair:
            AppRepairView(model: repairModel, onInspection: { checked, warnings, failed in
                pageCounts.inspections = (checked, warnings, failed)
            })
        case .appLanguage:
            AppLanguageView()
        case .autoArchive:
            ArchiveView(model: archiveModel, aiSettings: terminalManager.aiSettings)
        case .archiveCleaner:
            ArchiveCleanerView(queue: cleaningQueue)
        case .runner:
            RunnerView(store: runnerStore)
        case .pythonEnvironments:
            PythonEnvironmentView(store: pythonEnvironmentStore, runner: runnerStore, projects: projects,
                                  terminalManager: terminalManager)
        case .servers:
            ServerManagerView(manager: serverManager, xenStore: xenStore,
                              dependencies: ServerDependencies(sync: fileSyncStore, terminal: terminalManager, files: remoteFiles)) {
                openSFTP($0, directory: nil)
            }
        case .macLink:
            MacLinkView(manager: serverManager, openSFTP: openSFTP)
        case .remoteFiles:
            RemoteFileView(model: remoteFiles.active, workspace: remoteFiles, serverManager: serverManager, openSSH: openSSH)
                .id(remoteFiles.active.id)
        case .fileSync:
            FileSyncView(store: fileSyncStore, manager: serverManager)
        case .directoryComparison:
            DirectoryComparisonView(model: directoryComparison)
        case .pdfPageSizes:
            PDFPageSizesView(model: pdfPageSizes)
        case .fileEncoding:
            FileEncodingView(model: fileEncoding)
        case .environmentVariables:
            EnvironmentVariableView(service: environmentService, terminalManager: terminalManager)
        case .radixCalculator:
            RadixCalculatorView(calculator: radixCalculator)
        case .codexChats:
            CodexChatsView(onCounts: { total, archived in pageCounts.codex = (total, archived) })
        case .terminal:
            TerminalView(manager: terminalManager, serverManager: serverManager, openSFTP: openSFTP)
        case .sleepConfiguration:
            SleepConfigurationView()
        case .portManager:
            PortManagerView()
        case .hotspot:
            HotspotAssistantView()
        case .networkHealth:
            NetworkHealthView(store: .shared)
                .onAppear { NetworkHealthStore.shared.setPageVisible(true) }
                .onDisappear { NetworkHealthStore.shared.setPageVisible(false) }
        case .screenTranslation:
            ScreenTranslationView()
        case .qrCodeReader:
            QRCodeReaderView(model: qrCodeReader)
        case .imageMetadata:
            ImageMetadataView(model: imageMetadata)
        case .workdays:
            WorkdaysView(model: workdays)
        case .transferEstimate:
            TransferEstimateView(model: transferEstimate)
        case .desktopPet:
            DesktopPetView(controller: .shared)
        case .developer:
            HostsView()
        }
    }

    private func handlePetRequest() {
        guard let request = PetAlertSink.shared.takeRequest(blocked: AppVisibilityController.shared.hasModalEditor) else { return }
        let route: WorkspaceRoute
        switch request {
        case let .tool(destination, perform):
            route = WorkspaceRoute(destination: destination, perform: perform)
        case .ssh(let host):
            route = WorkspaceRoute(destination: .servers, perform: { quickConnectHost = host })
        case .terminal(let directory):
            route = WorkspaceRoute(destination: .terminal, perform: { terminalManager.openLocalSession(directory: directory.path) })
        case .draft(let text):
            route = WorkspaceRoute(destination: .aiChat) {
                Task { await aiChat.preparePetDraft(text, settings: terminalManager.aiSettings) }
            }
        }
        NotificationCenter.default.post(name: .inchspaceGoToTool, object: route)
    }

    private func openSFTP(_ server: Server, directory: String?) {
        WorkspaceRoute.request(.remoteFiles) { [serverManager, remoteFiles] in
            remoteFiles.open(server, in: serverManager, directory: directory)
        }
    }

    private func openSSH(_ tab: RemoteFileViewModel) {
        guard tab === remoteFiles.active, let directory = tab.sshDirectory else { return }
        let generation = tab.connectionGeneration
        WorkspaceRoute.request(.terminal) { [terminalManager, serverManager, weak tab] in
            guard let tab, tab.connectionGeneration == generation,
                  let current = tab.currentServer(in: serverManager) else { return }
            terminalManager.connect(to: current, using: serverManager, directory: directory)
        }
    }

    private func configureTerminalIntegration() {
        serverManager.terminalConnectionHandler = { [weak terminalManager, weak serverManager] server in
            let isSaved = serverManager?.servers.contains { $0.id == server.id } == true
            WorkspaceRoute.request(.terminal) {
                guard let terminalManager, let serverManager else { return }
                // A deferred navigation can outlive an edited or deleted server. Quick connections have no saved entry.
                let current = server.savedConnection(in: serverManager.servers)
                guard !isSaved || current != nil else { return }
                terminalManager.connect(to: current ?? server, using: serverManager)
            }
        }
    }
}

extension AIChatStore {
    @discardableResult
    func preparePetDraft(_ text: String, settings: TerminalAISettings) async -> Bool {
        guard !text.isEmpty, !Task.isCancelled else { return false }
        await start(settings: settings)
        while starting {
            guard !Task.isCancelled else { return false }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        guard !Task.isCancelled, selected != nil, startError == nil else { return false }
        newChat()
        guard let chat = selected, chat.info.isBlank, !Task.isCancelled else { return false }
        updateDraft(text, in: chat)
        return true
    }
}

extension Notification.Name {
    static let inchspaceSelectTerminal = Notification.Name("inchspace.selectTerminal")
}

#if DEBUG
struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView(repository: LaunchpadRepository(), runnerStore: RunnerStore(), xenStore: XenStore(),
                    serverManager: ServerManager(), terminalManager: TerminalManager(), aiChat: AIChatStore(),
                    remoteFiles: RemoteFileWorkspace(), fileSyncStore: FileSyncStore(),
                    pythonEnvironmentStore: PythonEnvironmentStore(), projects: ProjectStore(),
                    environmentService: EnvironmentVariableService(), pageCounts: AIChatPageCounts())
            .environmentObject(AppVisibilityController.shared)
    }
}
#endif
