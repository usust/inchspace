import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Build the list in launchpad order. Labels use the same limited context as local search.
struct LaunchpadUnavailableRow: Identifiable {
    let item: LaunchItem
    let subtitle: String
    var id: UUID { item.id }
    var actionTitle: String { item.category == .website ? "编辑网站…" : "重新定位…" }

    static func rows(in repository: LaunchpadRepository) -> [Self] {
        let unavailable = repository.library.items.filter { !$0.isAvailable }
        guard !unavailable.isEmpty else { return [] }
        let labels = WorkspaceEntry.distinguished(repository.library.shortcutCatalog(for: unavailable, includingAvailability: false))
        let rows = Dictionary(uniqueKeysWithValues: zip(unavailable, labels).map { item, label in
            (item.id, Self(item: item, subtitle: label.subtitle))
        })
        var result: [Self] = []
        for category in LaunchItemCategory.allCases {
            for entry in repository.rootEntries(in: category) {
                switch entry {
                case .item(let item):
                    if let row = rows[item.id] { result.append(row) }
                case .group(let group):
                    result.append(contentsOf: group.itemIDs.compactMap { rows[$0] })
                }
            }
        }
        return result
    }

    func isCurrent(in repository: LaunchpadRepository) -> Bool {
        repository.item(withID: id) == item
    }
}

struct LaunchpadUnavailableSheet: View {
    @ObservedObject var repository: LaunchpadRepository
    @Environment(\.dismiss) private var dismiss
    @State private var websiteRequest: WebsiteEditRequest?
    @State private var presentedError: PresentedError?

    var body: some View {
        let rows = LaunchpadUnavailableRow.rows(in: repository)
        AppEditorSheet("已知不可用的收藏（\(rows.count)）", subtitle: "包括打开失败或需要重新授权的入口。查看列表不会打开目标。", tool: .workspace) {
            Divider()
            VStack(spacing: 0) {
                if let error = repository.persistenceError {
                    AppBanner(error, severity: .error, actionTitle: "重新保存", retry: repository.saveImmediately)
                        .padding(.horizontal, AppTokens.compactMargin).padding(.top, AppTokens.inlineGap)
                }
                if rows.isEmpty {
                    if repository.persistenceError == nil {
                        ContentUnavailableView("没有已知不可用的收藏", systemImage: "checkmark.circle")
                    } else {
                        Text("收藏已在此窗口更新，尚未保存。")
                            .foregroundStyle(.secondary).frame(maxHeight: .infinity)
                    }
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(rows) { row in
                                shortcut(row)
                                if row.id != rows.last?.id { Divider() }
                            }
                        }.padding(.horizontal, AppTokens.compactMargin)
                    }
                }
            }.frame(height: 288)
        } footer: {
            if !rows.isEmpty {
                Text(rows.contains { $0.item.category == .website }
                     ? "编辑网站后，请返回启动台手动打开。打开成功才会从列表移除。"
                     : "重新选择应用或目录会保留名称、分组和位置。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            }
            Button("返回启动台", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
        }
        .sheet(item: $websiteRequest) { WebsiteEditorSheet(item: $0.item, repository: repository) }
        .alert(item: $presentedError) { error in
            Alert(title: Text(error.title), message: Text(error.message), dismissButton: .default(Text("好")))
        }
    }

    private func shortcut(_ row: LaunchpadUnavailableRow) -> some View {
        HStack(spacing: AppTokens.rowGap) {
            AppIconTile(symbol: row.item.category.librarySymbol)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.item.name).fontWeight(.medium)
                Text(row.subtitle).font(.callout).foregroundStyle(.secondary)
            }
            .lineLimit(1).truncationMode(.middle).help("\(row.item.name) · \(row.subtitle)")
            Spacer(minLength: 0)
            Button(row.actionTitle) {
                guard row.isCurrent(in: repository) else { presentedError = LaunchpadRelocation.changed; return }
                if row.item.category == .website { websiteRequest = WebsiteEditRequest(item: row.item) }
                else { LaunchpadRelocation.choose(row.item, in: repository) { presentedError = $0 } }
            }
            .fixedSize().accessibilityLabel("\(row.actionTitle) \(row.item.name) · \(row.subtitle)")
            .accessibilityIdentifier("launchpad.repair.\(row.id)")
        }.frame(minHeight: 56)
    }
}

/// Keep the existing single-item repair panel and its target checks common to every entry point.
@MainActor enum LaunchpadRelocation {
    static var changed: PresentedError {
        PresentedError(title: "无法更新入口", message: "入口状态已变化或已移除，请重新选择。")
    }

    static func choose(_ item: LaunchItem, in repository: LaunchpadRepository, onError: @escaping (PresentedError) -> Void) {
        guard canReplace(item, in: repository) else { onError(changed); return }
        let panel = NSOpenPanel()
        panel.title = "重新选择\(item.category.title)"
        panel.prompt = "使用此目标"
        panel.allowsMultipleSelection = false
        panel.canChooseFiles = item.category == .application
        panel.canChooseDirectories = item.category == .directory
        if item.category == .application { panel.allowedContentTypes = [.application] }
        let complete: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            do {
                if try !apply(url, to: item, in: repository) { onError(changed) }
            } catch {
                onError(PresentedError(title: "无法完成操作", message: error.localizedDescription))
            }
        }
        if let sheet = NSApp.keyWindow, sheet.sheetParent != nil {
            panel.beginSheetModal(for: sheet, completionHandler: complete)
        } else {
            panel.begin(completionHandler: complete)
        }
    }

    static func canReplace(_ item: LaunchItem, in repository: LaunchpadRepository) -> Bool {
        item.category != .website && repository.stillTargets(item) && repository.item(withID: item.id)?.isAvailable == false
    }

    /// Recheck the captured target after the panel closes, before creating a new bookmark.
    static func apply(_ url: URL, to item: LaunchItem, in repository: LaunchpadRepository) throws -> Bool {
        guard canReplace(item, in: repository) else { return false }
        let bookmark = try SecurityScopedBookmarkService.makeBookmark(for: url)
        let target: LaunchTarget = item.category == .application
            ? .application(bundleIdentifier: Bundle(url: url)?.bundleIdentifier ?? "", path: url.path)
            : .directory(path: url.path)
        try repository.updateItem(id: item.id, target: target, bookmarkData: bookmark)
        if FileManager.default.isReadableFile(atPath: url.path) { repository.markAvailable(itemID: item.id) }
        LaunchpadIconProvider.shared.invalidate(item)
        return true
    }
}
