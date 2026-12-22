//
//  inchspaceApp.swift
//  inchspace
//
//  Created by lyu on 8/3/26.
//
//  应用启动入口：创建主窗口并加载根视图。

import SwiftUI

@main
struct inchspaceApp: App {
    @NSApplicationDelegateAdaptor(InchspaceApplicationDelegate.self) private var appDelegate
    @StateObject private var updateManager = UpdateManager()
    @StateObject private var visibilityController = AppVisibilityController.shared

    var body: some Scene {
        Window("寸空间", id: "main") {
            WorkspaceRoot(appDelegate: appDelegate, updateManager: updateManager)
                .environmentObject(visibilityController)
        }
        .defaultLaunchBehavior(.presented)
        .defaultSize(width: 1280, height: 840)
        .windowResizability(.contentMinSize)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            ToolNavigationCommands()
            CommandGroup(after: .appInfo) {
                Button("检查更新…") {
                    updateManager.checkForUpdates()
                }
                .disabled(!updateManager.canCheckForUpdates)
            }
        }
        Settings {
            if appDelegate.presentsWorkspace {
                SettingsView(repository: appDelegate.repository, updateManager: updateManager, terminalManager: appDelegate.terminalManager)
                    .environmentObject(visibilityController)
            }
        }
        .windowResizability(.contentSize)
    }
}

/// Test hosts and duplicate instances must never mount the user's workspace.
private struct WorkspaceRoot: View {
    @ObservedObject var appDelegate: InchspaceApplicationDelegate
    let updateManager: UpdateManager
    @EnvironmentObject private var visibilityController: AppVisibilityController

    var body: some View {
        Group {
            if appDelegate.presentsWorkspace {
                ContentView(repository: appDelegate.repository, runnerStore: appDelegate.runnerStore, xenStore: appDelegate.xenStore,
                            serverManager: appDelegate.serverManager, terminalManager: appDelegate.terminalManager,
                            aiChat: appDelegate.aiChat, remoteFiles: appDelegate.remoteFiles, fileSyncStore: appDelegate.fileSyncStore,
                            pythonEnvironmentStore: appDelegate.pythonStore, projects: appDelegate.projects,
                            environmentService: appDelegate.environmentService, pageCounts: appDelegate.pageCounts,
                            updateManager: updateManager)
                    .background(MainWindowBridge(controller: visibilityController))
                    .background(WindowOpeningBridge(controller: visibilityController))
            } else { Color.clear }
        }
        // The unified toolbar contributes 52 pt to the outer window height.
        .frame(minWidth: 960, minHeight: 568)
    }
}
