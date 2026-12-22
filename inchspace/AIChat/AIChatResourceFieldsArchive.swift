import Foundation

private extension ArchiveFolder {
    var currentWorkspaceName: String { "当前工作区" }
}

extension AIChatResourceFields {
    static func archiveFields(_ model: ArchiveViewModel) -> [AIConfigField] {
        // Never bootstrap from chat. Loading an archive can recover moves and
        // resume a previously enabled watcher, independent of this request.
        let workspaces = Records<ArchiveFolder>(list: {
            guard model.loadError == nil, model.canInspectWorkspace, model.workspaceScope != nil,
                  let workspace = model.workspace else { throw AIChatToolError.unavailable }
            return [workspace]
        }, name: \.currentWorkspaceName, detail: { folder in
            "\(folder.url.lastPathComponent) · \(model.isWatching ? "已开启监听" : "未开启监听")"
        }, revision: { _ in
            try fingerprint(model.state.configuration) + fingerprint(model.archiveProvider) + fingerprint(model.preference)
                + fingerprint(model.workspaceScope?.identity)
        })
        func checkWorkspace(_ folder: ArchiveFolder) async throws {
            let revision = model.workspaceRevision
            guard let scope = model.workspaceScope, await model.isCurrentWorkspace(scope),
                  model.workspaceRevision == revision, model.workspace == folder,
                  model.canInspectWorkspace else { throw AIChatToolError.staleTarget }
            try Task.checkCancellation()
        }
        let risk = "保存后影响下一次整理的文件范围或命名。已开启监听时，后续变更可自动整理并向默认归档模型发送必要信息。"
        func currentRules() -> ArchiveExclusionRules { model.state.configuration.exclusionRules ?? .init() }
        func changeRules(_ folder: ArchiveFolder, edit: (inout ArchiveExclusionRules) throws -> Void) async throws {
            try await checkWorkspace(folder)
            var rules = currentRules()
            try edit(&rules)
            try await model.updateExclusions(directories: model.state.configuration.exclusions, rules: rules)
        }
        func exclusionField(_ key: String, _ title: String, extensions: Bool) -> AIConfigField {
            func parse(_ value: AIConfigValue) throws -> [String] {
                guard case .string(let text) = value,
                      let parsed = try? ArchiveExclusionRules.parse(extensions: extensions ? text : "",
                                                                     keywords: extensions ? "" : text, maximumMB: "")
                else { throw AIChatToolError.invalidCall }
                let entries = extensions ? parsed.extensions : parsed.keywords
                guard entries.joined(separator: ",") == text else { throw AIChatToolError.invalidCall }
                return entries
            }
            return workspaces.field(key, "自动归档当前工作区\(title)完整列表，英文逗号分隔", .text(1024),
                                    reset: .string(""), risk: risk, privateValue: true,
                                    validate: { _ = try parse($0) }, read: { _ in
                let rules = currentRules()
                let entries = extensions ? rules.extensions : rules.keywords
                let value = AIConfigValue.string(entries.joined(separator: ","))
                guard AIConfigKind.text(1024).accepts(value), try parse(value) == entries else { throw AIChatToolError.unavailable }
                return value
            }) { folder, value in
                let entries = try parse(value)
                try await changeRules(folder) { rules in
                    if extensions { rules.extensions = entries } else { rules.keywords = entries }
                }
            }
        }
        return [
            workspaces.field("archive.preference", "自动归档当前工作区整理偏好", .text(2000),
                             reset: .string(ArchiveConvention.defaultPreference), risk: risk, privateValue: true,
                             validate: { value in
                guard case .string(let text) = value, !text.isEmpty, text == text.trimmingCharacters(in: .whitespacesAndNewlines)
                else { throw AIChatToolError.invalidCall }
            }, read: { _ in
                guard AIConfigKind.text(2000).accepts(.string(model.preference)) else { throw AIChatToolError.unavailable }
                return .string(model.preference)
            }) { folder, value in
                guard case .string(let preference) = value else { throw AIChatToolError.invalidCall }
                try await checkWorkspace(folder)
                try await model.savePreference(preference)
            },
            exclusionField("archive.excludedExtensions", "排除扩展名（小写无点）", extensions: true),
            exclusionField("archive.excludedKeywords", "排除文件名关键词", extensions: false),
            workspaces.field("archive.maxMB", "自动归档当前工作区文件大小上限 MB，0 不限制", .int(0...Int.max / 1_000_000),
                             reset: .int(0), risk: risk, read: { _ in
                guard let bytes = currentRules().maxBytes else { return .int(0) }
                guard bytes > 0, bytes.isMultiple(of: 1_000_000) else { throw AIChatToolError.unavailable }
                return .int(Int(bytes / 1_000_000))
            }) { folder, value in
                guard case .int(let size) = value else { throw AIChatToolError.invalidCall }
                try await changeRules(folder) { $0.maxBytes = size == 0 ? nil : Int64(size) * 1_000_000 }
            }
        ]
    }
}
