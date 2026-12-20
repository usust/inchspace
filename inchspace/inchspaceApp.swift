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

    @StateObject private var repository = LaunchpadRepository()
    @StateObject private var terminalManager = TerminalManager()

    var body: some Scene {
        Window("寸空间", id: "main") {
            ContentView(repository: repository, terminalManager: terminalManager, aiChat: appDelegate.aiChat, remoteFiles: appDelegate.remoteFiles)
                // The unified toolbar contributes 52 pt to the outer window height.
                .frame(minWidth: 960, minHeight: 568)
                .environmentObject(visibilityController)
                .background(MainWindowBridge(controller: visibilityController))
                .background(WindowOpeningBridge(controller: visibilityController))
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
            SettingsView(repository: repository, updateManager: updateManager, terminalManager: terminalManager)
                .environmentObject(visibilityController)
        }
        .windowResizability(.contentSize)
    }
}
