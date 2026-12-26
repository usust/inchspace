//
//  LaunchpadModels.swift
//  inchspace
//
//  启动台的可持久化领域模型。所有页面、排序和分组信息都以这里的数据为准。
//

import CoreGraphics
import Foundation

enum LaunchItemCategory: String, Codable, CaseIterable, Identifiable {
    case application
    case directory
    case website

    var id: String { rawValue }

    nonisolated var title: String {
        switch self {
        case .application: "应用"
        case .directory: "目录"
        case .website: "网站"
        }
    }

    var sectionTitle: String { self == .application ? "应用收藏" : title }

    var addTitle: String {
        switch self {
        case .application: "添加应用"
        case .directory: "添加目录"
        case .website: "添加网站"
        }
    }

    var emptyDescription: String {
        switch self {
        case .application: "选择常用应用添加到启动台，支持一次选择多个。"
        case .directory: "添加常用目录，以便快速在访达中打开"
        case .website: "保存经常访问的网站快捷方式"
        }
    }
}

nonisolated enum LaunchTarget: Codable, Hashable {
    case application(bundleIdentifier: String, path: String?)
    case directory(path: String)
    case website(url: String)

    /// 用于阻止重复快捷方式；文件路径采用标准化形式，网址忽略末尾斜杠。
    nonisolated var deduplicationKey: String {
        switch self {
        case let .application(bundleIdentifier, path):
            if !bundleIdentifier.isEmpty {
                return "application:\(bundleIdentifier.lowercased())"
            }
            return "application-path:\(Self.standardizedPath(path ?? ""))"
        case let .directory(path):
            return "directory:\(Self.standardizedPath(path))"
        case let .website(url):
            // Paths, query values and fragments can be case-sensitive. Never merge them during library repair.
            guard var components = URLComponents(string: url), let host = components.host else { return "website:\(url)" }
            components.scheme = components.scheme?.lowercased()
            components.host = host.lowercased()
            let normalized = components.string ?? url
            if components.query == nil, components.fragment == nil {
                return "website:\(normalized.trimmingCharacters(in: CharacterSet(charactersIn: "/")))"
            }
            return "website:\(normalized)"
        }
    }

    nonisolated private static func standardizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }
}

nonisolated struct LaunchItem: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var category: LaunchItemCategory
    var target: LaunchTarget
    var iconReference: String?
    var pageIndex: Int
    var orderIndex: Int
    var groupID: UUID?
    var isAvailable: Bool
    /// 由用户收藏的应用和目录的安全作用域书签。
    var bookmarkData: Data?

    init(
        id: UUID = UUID(),
        name: String,
        category: LaunchItemCategory,
        target: LaunchTarget,
        iconReference: String? = nil,
        pageIndex: Int = 0,
        orderIndex: Int = 0,
        groupID: UUID? = nil,
        isAvailable: Bool = true,
        bookmarkData: Data? = nil
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.target = target
        self.iconReference = iconReference
        self.pageIndex = pageIndex
        self.orderIndex = orderIndex
        self.groupID = groupID
        self.isAvailable = isAvailable
        self.bookmarkData = bookmarkData
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case category
        case target
        case iconReference
        case pageIndex
        case orderIndex
        case groupID
        case isAvailable
        case bookmarkData
    }

    /// Older flat shortcut records did not contain the launchpad-only fields.
    /// Decode them with safe defaults so upgrading never discards an existing item.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try container.decode(String.self, forKey: .name)
        category = try container.decode(LaunchItemCategory.self, forKey: .category)
        target = try container.decode(LaunchTarget.self, forKey: .target)
        iconReference = try container.decodeIfPresent(String.self, forKey: .iconReference)
        pageIndex = try container.decodeIfPresent(Int.self, forKey: .pageIndex) ?? 0
        orderIndex = try container.decodeIfPresent(Int.self, forKey: .orderIndex) ?? 0
        groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
        isAvailable = try container.decodeIfPresent(Bool.self, forKey: .isAvailable) ?? true
        bookmarkData = try container.decodeIfPresent(Data.self, forKey: .bookmarkData)
    }
}

nonisolated struct LaunchGroup: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    var category: LaunchItemCategory
    var pageIndex: Int
    var orderIndex: Int
    var itemIDs: [UUID]

    init(
        id: UUID = UUID(),
        name: String,
        category: LaunchItemCategory,
        pageIndex: Int = 0,
        orderIndex: Int = 0,
        itemIDs: [UUID]
    ) {
        self.id = id
        self.name = name
        self.category = category
        self.pageIndex = pageIndex
        self.orderIndex = orderIndex
        self.itemIDs = itemIDs
    }
}

enum LaunchEntry: Identifiable, Codable, Hashable {
    case item(LaunchItem)
    case group(LaunchGroup)

    var id: UUID {
        switch self {
        case let .item(item): item.id
        case let .group(group): group.id
        }
    }

    var pageIndex: Int {
        switch self {
        case let .item(item): item.pageIndex
        case let .group(group): group.pageIndex
        }
    }

    var orderIndex: Int {
        switch self {
        case let .item(item): item.orderIndex
        case let .group(group): group.orderIndex
        }
    }

    var displayName: String {
        switch self {
        case let .item(item): item.name
        case let .group(group): group.name
        }
    }
}

struct LaunchPage {
    let entries: [LaunchEntry]
}

nonisolated struct LaunchpadLayoutPreferences: Codable, Equatable {
    static let rowRange = 2...6
    static let columnRange = 3...8
    let rows: Int
    let columns: Int
    var capacity: Int { rows * columns }

    init(rows: Int = 4, columns: Int = 6) {
        self.rows = min(max(rows, Self.rowRange.lowerBound), Self.rowRange.upperBound)
        self.columns = min(max(columns, Self.columnRange.lowerBound), Self.columnRange.upperBound)
    }

    private enum CodingKeys: String, CodingKey { case rows, columns }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            rows: try values.decodeIfPresent(Int.self, forKey: .rows) ?? 4,
            columns: try values.decodeIfPresent(Int.self, forKey: .columns) ?? 6
        )
    }
}

nonisolated struct LaunchpadLibrary: Codable, Equatable {
    static let currentVersion = 2

    var version: Int = Self.currentVersion
    var items: [LaunchItem] = []
    var groups: [LaunchGroup] = []
    var selectedPages: [LaunchItemCategory: Int] = [:]
    var layout = LaunchpadLayoutPreferences()

    private enum CodingKeys: String, CodingKey {
        case version
        case items
        case groups
        case selectedPages
        case layout
    }

    // CodingKeys omits unknown fields, so its allKeys cannot distinguish a foreign object from legacy {}.
    private struct LibraryField: CodingKey {
        let stringValue: String
        let intValue: Int? = nil
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    init(
        version: Int = Self.currentVersion,
        items: [LaunchItem] = [],
        groups: [LaunchGroup] = [],
        selectedPages: [LaunchItemCategory: Int] = [:],
        layout: LaunchpadLayoutPreferences = LaunchpadLayoutPreferences()
    ) {
        self.version = version
        self.items = items
        self.groups = groups
        self.selectedPages = selectedPages
        self.layout = layout
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        if !container.contains(.items), try decoder.container(keyedBy: LibraryField.self).allKeys.isEmpty {
            items = []
        } else {
            items = try container.decode([LaunchItem].self, forKey: .items)
        }
        groups = try container.decodeIfPresent([LaunchGroup].self, forKey: .groups) ?? []
        layout = try container.decodeIfPresent(LaunchpadLayoutPreferences.self, forKey: .layout) ?? LaunchpadLayoutPreferences()
        selectedPages = try container.decodeIfPresent(
            [LaunchItemCategory: Int].self,
            forKey: .selectedPages
        ) ?? [:]
    }
}

extension LaunchpadLibrary {
    /// 备份只保存可移植的数据；沙盒授权和可用性判断都属于当前设备。
    func portableCopy() -> LaunchpadLibrary {
        var copy = self
        copy.selectedPages = [:]
        for index in copy.items.indices {
            copy.items[index].bookmarkData = nil
            copy.items[index].isAvailable = true
        }
        return copy
    }

    /// 导入布局覆盖本地布局时，恢复仍与同一目标匹配的本机授权和状态。
    func restoringDeviceState(from local: LaunchpadLibrary) -> LaunchpadLibrary {
        let localItems = Dictionary(uniqueKeysWithValues: local.items.map { ($0.id, $0) })
        var copy = portableCopy()
        copy.selectedPages = local.selectedPages
        for index in copy.items.indices {
            guard let localItem = localItems[copy.items[index].id],
                  localItem.target == copy.items[index].target else { continue }
            copy.items[index].bookmarkData = localItem.bookmarkData
            copy.items[index].isAvailable = localItem.isAvailable
        }
        return copy
    }
}

struct LaunchDragState: Equatable {
    enum Phase: Equatable {
        case idle
        case pressing
        case editing
        case dragging
        case hoveringForFolder
        case folderReady
        case edgePaging
    }

    var phase: Phase = .idle
    var pressedEntryID: UUID?
    var pressStartLocation: CGPoint?
    var isLongPressEligible = false
    var draggedEntryID: UUID?
    var currentPageIndex: Int?
    var proposedIndex: Int?
    var folderMergeTargetID: UUID?
    var folderHoverStartLocation: CGPoint?
    var isDraggingFromGroup = false

    static let idle = LaunchDragState()

    var isEditing: Bool {
        switch phase {
        case .editing, .dragging, .hoveringForFolder, .folderReady, .edgePaging: true
        case .idle, .pressing: false
        }
    }

    var allowsAdding: Bool { !isEditing }

    var isDragging: Bool {
        switch phase {
        case .dragging, .hoveringForFolder, .folderReady, .edgePaging: true
        case .idle, .pressing, .editing: false
        }
    }

    var isFolderMergeReady: Bool { phase == .folderReady }
}
