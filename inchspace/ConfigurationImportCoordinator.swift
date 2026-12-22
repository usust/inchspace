import Foundation

@MainActor
struct ConfigurationImportCoordinator {
    struct Result {
        let recoveryURL: URL
        let sections: Set<ConfigurationBackup.Section>
        let itemCount: Int
        let needsAuthorizationCount: Int
    }

    let recoveryDirectory: URL
    private let defaults: UserDefaults
    private let writeRecovery: @MainActor (ConfigurationBackup, URL) throws -> Void
    private let applyPreferences: @MainActor (AppWindowPreferences, PortableAppPreferences) throws -> Void

    init(
        recoveryDirectory: URL? = nil,
        defaults: UserDefaults = .standard,
        writeRecovery: @escaping @MainActor (ConfigurationBackup, URL) throws -> Void = { try $0.write(to: $1) },
        applyPreferences: @escaping @MainActor (AppWindowPreferences, PortableAppPreferences) throws -> Void = {
            $0.applyPortablePreferences($1)
        }
    ) {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        self.recoveryDirectory = recoveryDirectory ?? base
            .appendingPathComponent("vip.lylab.inchspace", isDirectory: true)
            .appendingPathComponent("ConfigurationBackups", isDirectory: true)
        self.writeRecovery = writeRecovery
        self.defaults = defaults
        self.applyPreferences = applyPreferences
    }

    func snapshot(repository: LaunchpadRepository, preferences: AppWindowPreferences,
                  sections: Set<ConfigurationBackup.Section> = ConfigurationBackup.legacySections) throws -> ConfigurationBackup {
        guard !sections.isEmpty else { throw ConfigurationImportError.invalidSelection }
        let document = ConfigurationBackup(
            library: sections.contains(.library) ? try repository.configurationSnapshot() : nil,
            preferences: sections.contains(.preferences) ? preferences.portablePreferences : nil,
            layout: sections.contains(.layout) ? layoutSnapshot : nil,
            tools: sections.contains(.tools) ? toolsSnapshot : nil,
            appVersion: AppVersion.shortVersion
        )
        _ = try document.encoded()
        return document
    }

    private var layoutSnapshot: ConfigurationBackup.Layout {
        ConfigurationBackup.Layout(
            pinnedTools: PinnedTools(rawValue: defaults.string(forKey: PinnedTools.storageKey) ?? "").rawValue,
            overviewModules: OverviewModules(rawValue: defaults.string(forKey: OverviewModules.storageKey) ?? "").rawValue,
            showsFavorites: defaults.bool(forKey: "overview.showFavorites")
        )
    }

    private var toolsSnapshot: ConfigurationBackup.ToolPreferences {
        // Follow the live owners' fallbacks so an old, unsupported preference cannot block
        // the recovery snapshot when the user imports a replacement for that very section.
        let layout = defaults.string(forKey: "archive.browser.layout").flatMap(ArchiveBrowserLayout.init(rawValue:)) ?? .list
        let size = defaults.string(forKey: "desktopPet.size").flatMap(PetSize.init(rawValue:)) ?? .medium
        return ConfigurationBackup.ToolPreferences(
            archiveLayout: layout.rawValue,
            petSize: size.rawValue,
            bubbleSeconds: min(60, max(3, defaults.object(forKey: "desktopPet.seconds") as? Int ?? 8)),
            chatSidebarVisible: defaults.object(forKey: "aiChat.historyVisible") as? Bool ?? true
        )
    }

    /// Fixed keys only. The JSON never supplies a defaults key, executable action or authorization.
    private func changes(for document: ConfigurationBackup, sections: Set<ConfigurationBackup.Section>) -> [String: Any] {
        var values: [String: Any] = [:]
        if sections.contains(.layout), let layout = document.layout {
            values[PinnedTools.storageKey] = layout.pinnedTools
            values[OverviewModules.storageKey] = layout.overviewModules
            values["overview.showFavorites"] = layout.showsFavorites
        }
        if sections.contains(.tools), let tools = document.tools {
            values["archive.browser.layout"] = tools.archiveLayout
            values["desktopPet.size"] = tools.petSize
            values["desktopPet.seconds"] = tools.bubbleSeconds
            values["aiChat.historyVisible"] = tools.chatSidebarVisible
        }
        return values
    }

    func importConfiguration(
        _ document: ConfigurationBackup,
        repository: LaunchpadRepository,
        preferences: AppWindowPreferences,
        sections requested: Set<ConfigurationBackup.Section>? = nil
    ) throws -> Result {
        // Validate even documents constructed in memory, before touching current state.
        _ = try document.encoded()
        let sections = requested ?? document.sections
        guard !sections.isEmpty, sections.isSubset(of: document.sections) else { throw ConfigurationImportError.invalidSelection }
        let originalLibrary = sections.contains(.library) ? try repository.configurationSnapshot() : nil
        let originalPreferences = preferences.portablePreferences
        let recovery = try snapshot(repository: repository, preferences: preferences, sections: sections)
        let changes = changes(for: document, sections: sections)
        let originalValues = changes.keys.map { ($0, defaults.object(forKey: $0)) }
        let recoveryURL = recoveryDirectory.appendingPathComponent(
            "before-import-\(UUID().uuidString).\(ConfigurationBackup.fileExtension)"
        )
        do {
            try FileManager.default.createDirectory(at: recoveryDirectory, withIntermediateDirectories: true)
            try writeRecovery(recovery, recoveryURL)
            guard try ConfigurationBackup.readData(from: recoveryURL) == recovery.encoded() else {
                throw ConfigurationImportError.recoveryMismatch
            }
        } catch {
            throw ConfigurationImportError.backupFailed(error.localizedDescription)
        }

        let replacement = originalLibrary.map { Self.preparedLibrary(document.library, local: $0) }
        do {
            if let replacement { try repository.replaceConfiguration(replacement) }
        } catch {
            throw ConfigurationImportError.importFailed(error.localizedDescription, recoveryURL)
        }
        do {
            for (key, value) in changes { defaults.set(value, forKey: key) }
            if sections.contains(.preferences) {
                try applyPreferences(preferences, document.preferences)
                guard preferences.portablePreferences == document.preferences else { throw ConfigurationImportError.preferenceWriteFailed }
            }
            if sections.contains(.layout) && layoutSnapshot != document.layout || sections.contains(.tools) && toolsSnapshot != document.tools {
                throw ConfigurationImportError.preferenceWriteFailed
            }
        } catch {
            let importError = error.localizedDescription
            var rollbackErrors: [String] = []
            for (key, value) in originalValues {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
            if let originalLibrary {
                do { try repository.replaceConfiguration(originalLibrary) }
                catch { rollbackErrors.append(error.localizedDescription) }
            }
            if sections.contains(.preferences) {
                do { try applyPreferences(preferences, originalPreferences) }
                catch { rollbackErrors.append(error.localizedDescription) }
            }
            if !rollbackErrors.isEmpty {
                throw ConfigurationImportError.rollbackFailed(importError, rollbackErrors.joined(separator: "；"), recoveryURL)
            }
            throw ConfigurationImportError.importFailed(importError, recoveryURL)
        }
        if defaults === UserDefaults.standard, sections.contains(.tools), let tools = document.tools,
           let size = PetSize(rawValue: tools.petSize), let layout = ArchiveBrowserLayout(rawValue: tools.archiveLayout) {
            // AppStorage updates automatically. These preferences also have live in-memory owners.
            ArchiveViewModel.shared.browserLayout = layout
            DesktopPetController.shared.size = size
            DesktopPetController.shared.alerts.seconds = tools.bubbleSeconds
        }
        return Result(
            recoveryURL: recoveryURL,
            sections: sections,
            itemCount: replacement?.items.count ?? 0,
            needsAuthorizationCount: replacement?.items.filter { !$0.isAvailable }.count ?? 0
        )
    }

    static func preparedLibrary(_ imported: LaunchpadLibrary, local: LaunchpadLibrary) -> LaunchpadLibrary {
        var result = imported.restoringDeviceState(from: local)
        let localByID = Dictionary(local.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in result.items.indices {
            let item = result.items[index]
            result.items[index].iconReference = ConfigurationBackup.portableIcon(item.iconReference)
            if case .website = item.target {
                result.items[index].isAvailable = true
            } else if let existing = localByID[item.id], existing.target == item.target,
                      existing.bookmarkData != nil {
                result.items[index].isAvailable = existing.isAvailable
            } else {
                result.items[index].isAvailable = false
            }
        }
        for category in LaunchItemCategory.allCases {
            let itemPages = result.items.filter { $0.category == category && $0.groupID == nil }.map(\.pageIndex)
            let groupPages = result.groups.filter { $0.category == category }.map(\.pageIndex)
            let lastPage = (itemPages + groupPages).max() ?? 0
            result.selectedPages[category] = min(max(local.selectedPages[category, default: 0], 0), lastPage)
        }
        return result
    }
}

enum ConfigurationImportError: LocalizedError {
    case invalidSelection, preferenceWriteFailed, recoveryMismatch
    case unreadableLocalData
    case backupFailed(String)
    case importFailed(String, URL)
    case rollbackFailed(String, String, URL)

    var errorDescription: String? {
        switch self {
        case .invalidSelection: "请至少选择一个备份中包含的分区。"
        case .preferenceWriteFailed: "配置偏好写入后校验失败。"
        case .recoveryMismatch: "恢复文件与导入前的配置不一致。"
        case .unreadableLocalData:
            "当前启动台数据读取失败。为避免覆盖原文件，已停止导出或导入，请先恢复本机数据。"
        case let .backupFailed(message):
            "无法创建导入前的恢复备份，未修改当前配置：\(message)"
        case let .importFailed(message, url):
            "导入失败，原配置已保留或恢复：\(message)\n恢复备份：\(url.path)"
        case let .rollbackFailed(message, rollback, url):
            "导入失败：\(message)\n恢复原配置时也遇到问题：\(rollback)\n请保留并手动导入恢复备份：\(url.path)"
        }
    }
}
