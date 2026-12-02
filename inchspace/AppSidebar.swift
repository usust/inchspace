import SwiftUI

struct AppSidebar: View {
    @Binding var selection: SidebarDestination?
    var showSearch: () -> Void = {}
    @AppStorage(PinnedTools.storageKey) private var pins = PinnedTools()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable().frame(width: 41, height: 41)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text("寸空间").font(.system(size: 19, weight: .semibold))
                    Text(verbatim: "Inchspace").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            .padding(.horizontal, 17)
            .padding(.top, 8)
            .padding(.bottom, 17)

            Button(action: showSearch) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                    Text("搜索工具")
                    Spacer()
                    Text(verbatim: "⇧⌘P").font(.caption.monospaced())
                }
                .foregroundStyle(.secondary)
                .font(.callout)
                .padding(.horizontal, 12)
                .frame(height: 32)
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .appGlassSurface(cornerRadius: 16)
            .padding(.horizontal, 15)
            .padding(.bottom, 7)

            List(selection: $selection) {
                ForEach(SidebarDestination.workspaceItems, content: row)
                    .dropDestination(for: SidebarDestination.self, action: pinDroppedTools)
                if !pins.destinations.isEmpty {
                    Section("已固定") {
                        ForEach(pins.destinations) { item in
                            row(item)
                                .contextMenu {
                                    Button("取消固定", systemImage: "pin.slash") { pins.unpin(item) }
                                }
                        }
                        .dropDestination(for: SidebarDestination.self, action: pinDroppedTools)
                    }
                }
            }
            .listStyle(.sidebar)

            Divider().padding(.horizontal, 17)
            Button { selection = .settings } label: {
                HStack(spacing: 10) {
                    Image(systemName: "gearshape").frame(width: 20)
                    Text("设置")
                    Spacer()
                    Text(verbatim: "⌘ ,").font(.caption.monospaced()).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 11).frame(height: 35)
                .background(selection == .settings ? AppPalette.pine.opacity(0.14) : .clear, in: .rect(cornerRadius: 10))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == .settings ? .isSelected : [])
            .padding(12)
        }
        .navigationSplitViewColumnWidth(min: 196, ideal: 218, max: 280)
    }

    private func pinDroppedTools(_ items: [SidebarDestination], at _: Int) {
        for item in items { pins.pin(item) }
    }

    private func row(_ item: SidebarDestination) -> some View {
        Label {
            Text(item.title).font(.system(size: 13, weight: selection == item ? .semibold : .regular))
        } icon: {
            Image(systemName: item.systemImage)
                .symbolVariant(selection == item ? .fill : .none)
                .foregroundStyle(selection == item ? AppPalette.pine : AppPalette.slate)
                .font(.system(size: 14, weight: .medium))
                .frame(width: 20)
        }
        .padding(.vertical, 2)
        .tag(item)
    }
}
