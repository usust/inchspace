import Combine
import SwiftUI

struct AppNavigationShell<Detail: View>: View {
    @Binding var selection: SidebarDestination?
    @ViewBuilder var detail: () -> Detail
    @State private var showsSearch = false
    @AppStorage("navigation.recentTools") private var recentToolIDs = ""

    var body: some View {
        NavigationSplitView {
            AppSidebar(selection: $selection) { showsSearch = true }
        } detail: {
            GeometryReader { geometry in
                // Keep large table and terminal content from moving the split divider on resize.
                detail()
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                    .background(AppPageBackground())
            }
        }
        .navigationSplitViewStyle(.balanced)
        .environment(\.openDestination, OpenDestinationAction(selection: $selection))
        .onReceive(NotificationCenter.default.publisher(for: .inchspaceShowToolSearch)) { _ in
            showsSearch = true
        }
        .onChange(of: selection) { _, target in
            guard let target, target.section != nil else { return }
            let updated = [target] + recentTools.filter { $0 != target }
            recentToolIDs = updated.prefix(5).map(\.rawValue).joined(separator: ",")
        }
        .sheet(isPresented: $showsSearch) {
            ToolSearchView(recent: recentTools) { destination in
                showsSearch = false
                selection = destination
            }
        }
    }

    private var recentTools: [SidebarDestination] {
        recentToolIDs.split(separator: ",").compactMap { SidebarDestination(rawValue: String($0)) }
    }
}

extension Notification.Name {
    static let inchspaceShowToolSearch = Notification.Name("inchspace.showToolSearch")
}

struct ToolNavigationCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(after: .sidebar) {
            Button("搜索工具…") {
                openWindow(id: "main")
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: .inchspaceShowToolSearch, object: nil)
                }
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
        }
    }
}
