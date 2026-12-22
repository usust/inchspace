import Foundation
import Observation

/// A plan lives for one call. Resource IDs are resolved locally, never accepted as tool arguments.
@MainActor @Observable
final class AIConfigPlan {
    struct Row {
        let field: AIConfigField
        let proposed: AIConfigValue?
        var choices: [AIConfigTarget] = []
        var group = ""
        var creating: String?
        var requiresPicker = false
        var baseline: AIConfigValue?
    }
    let rows: [Row]
    let undoID: UUID?
    var selection: [String: UUID] = [:]

    init(_ rows: [Row], undoID: UUID? = nil) {
        self.rows = rows
        self.undoID = undoID
        for row in rows where !row.requiresPicker && row.choices.count == 1 { selection[row.group] = row.choices.first?.id }
    }

    var needsSelection: Bool { rows.contains { !$0.choices.isEmpty && target($0) == nil } }
    var unchanged: Bool { !rows.isEmpty && rows.allSatisfy { $0.proposed != nil && $0.proposed == $0.baseline } }
    var hasRisk: Bool {
        // Undo re-evaluates risk per item and skips anything no longer reversible.
        guard undoID == nil else { return false }
        return rows.contains { row in
            guard row.proposed != nil, row.proposed != row.baseline else { return false }
            if !row.choices.isEmpty, target(row) == nil { return row.choices.contains { row.field.risk(for: $0.id) != nil } }
            return row.field.risk(for: target(row)?.id) != nil
        }
    }
    var changesProvider: Bool {
        rows.contains { $0.proposed != nil && ($0.field.key.hasPrefix("ai.provider") || ["ai.defaultModel", "ai.addProvider"].contains($0.field.key)) }
    }
    func target(_ row: Row) -> AIConfigTarget? {
        row.choices.first { $0.id == selection[row.group] }
    }
}

/// Keep only the latest reversible edit per conversation, in memory. Never serialize this into the transcript.
@MainActor
struct AIConfigUndo {
    struct Entry {
        let key: String
        let targetID: UUID?
        let before: AIConfigValue
        let after: AIConfigValue
    }
    let recordID: UUID
    let requestID: UUID?
    let changes: [Entry]
}

@MainActor
final class AIChatConfiguration {
    struct Result {
        var summary: String
        var detail: String?
        var failed = false
        var localOnly = false
    }
    private let fields: [String: AIConfigField]
    private var committing = false

    init(_ fields: [AIConfigField]) {
        self.fields = Dictionary(uniqueKeysWithValues: fields.map { ($0.key, $0) })
    }

    private static let aliases = ["启动台": "launchpad", "运行中心": "runner", "任务": "runner", "文件同步": "sync",
                                  "桌宠": "pet", "桌面宠物": "pet", "归档": "archive", "终端": "terminal",
                                  "服务商": "ai", "服务器": "server", "项目": "project", "字体大小": "fontSize",
                                  "快捷键": "shortcuts", "侧栏": "sidebar", "通知": "petAlerts", "气泡": "bubbleSeconds"]
    private static let fieldTerms = ["launchpad.rows": ["行", "rows"], "launchpad.columns": ["列", "columns"],
                                     "terminal.fontSize": ["字号", "字体大小", "font size"], "pet.bubbleSeconds": ["气泡", "bubble"],
                                     "terminal.fontFamily": ["字体", "font family"], "terminal.lineHeight": ["行高", "line height"]]
    private static let genericTerms: Set<String> = ["启动", "动台", "运行", "行中", "中心", "终端", "任务", "桌宠", "同步", "服务", "务器",
                                                    "项目", "总览", "侧栏", "显示", "设置", "开启", "新终", "自动", "窗口", "归档"]

    /// Restrict automatic edits to what is recognizable in the current user message.
    /// If a proposed field or a free-form value is unexpected, present the local review card.
    func needsReview(_ action: AIChatToolAction, question: String) -> Bool {
        guard action.tool == .updateSettings, let items = action.config?.items else { return false }
        let numbers = Set(question.split(whereSeparator: { !$0.isNumber }).map(String.init))
        return items.contains { item in
            guard let field = fields[item.key] else { return true }
            if item.reset && question.range(of: #"默认|重置|还原|恢复|reset|default"#, options: [.regularExpression, .caseInsensitive]) == nil { return true }
            if case .string(let value) = item.value, field.privateValue,
               !value.isEmpty && !question.localizedCaseInsensitiveContains(value) { return true }
            if case .int(let value) = item.value, !numbers.contains(String(value)),
               question.range(of: #"(?:[零一二两三四五六七八九十百]+\s*[行列秒分号]|增加|减小|降低|调[大小高低]|放大|缩小|默认|重置)"#, options: .regularExpression) == nil { return true }
            if question.localizedCaseInsensitiveContains(item.key) { return false }
            if let words = Self.fieldTerms[item.key] { return !words.contains(where: question.localizedCaseInsensitiveContains) }
            if item.key.hasSuffix(".name") && (question.contains("改名") || question.contains("重命名")) { return false }
            let title = field.displayTitle
            return !title.indices.dropLast().contains {
                let term = String(title[$0...].prefix(2))
                return !Self.genericTerms.contains(term) && question.localizedCaseInsensitiveContains(term)
            }
        }
    }

    func catalog(_ query: String, staticOnly: Bool = false) -> String {
        let terms = query.components(separatedBy: .init(charactersIn: " ,，、与和")).filter { !$0.isEmpty }
        let ranked = fields.values.compactMap { field -> (Int, AIConfigField)? in
            // This choice list depends on installed executables. Only return it through a permitted tool result.
            if staticOnly && field.key == "terminal.shell" { return nil }
            var score = 0
            for term in terms {
                let alias = Self.aliases[term] ?? term
                if field.key.localizedCaseInsensitiveCompare(alias) == .orderedSame { score += 40 }
                if field.key.localizedCaseInsensitiveContains(alias) { score += 5 }
                if field.title.localizedCaseInsensitiveContains(term) { score += 10 }
                if term.count > 1 {
                    for index in term.indices.dropLast() where field.title.contains(term[index...].prefix(2)) { score += 1 }
                }
            }
            return score > 0 ? (score, field) : nil
        }.sorted { $0.0 == $1.0 ? $0.1.key < $1.1.key : $0.0 > $1.0 }
        guard !ranked.isEmpty else {
            let modules = Set(fields.keys.compactMap { $0.split(separator: ".").first.map(String.init) })
            return "没有匹配配置，试用更短的关键词。模块有 " + modules.sorted().joined(separator: "、")
        }
        return Self.bounded(ranked.map { $0.1.definition }, more: "还有其他结果，请缩小查询范围。")
    }

    /// Only schema metadata. This never invokes a field reader or resolves a local target.
    func schemaHints(for question: String) -> String? {
        let text = String(question.prefix(128))
        guard text.count >= 2 else { return nil }
        let matches = catalog(text, staticOnly: true)
        return matches.hasPrefix("没有匹配配置") ? nil : matches
    }

    /// Tool-call arguments come from the provider, but object names and private values have no
    /// place in follow-up requests. The call ID still links the result to the correct tool.
    func sanitized(_ call: AIChatToolCall, action: AIChatToolAction) throws -> AIChatToolCall {
        guard let items = action.config?.items, !items.isEmpty else { return call }
        let key = action.tool == .readSettings ? "fields" : "changes"
        let object = try JSONSerialization.jsonObject(with: Data(call.arguments.utf8)) as? [String: Any]
        guard var rows = object?[key] as? [[String: Any]], rows.count == items.count else { throw AIChatToolError.invalidCall }
        for i in items.indices {
            rows[i].removeValue(forKey: "target")
            if fields[items[i].key]?.privateValue != false, rows[i]["value"] != nil { rows[i]["value"] = "[仅本机]" }
        }
        let data = try JSONSerialization.data(withJSONObject: [key: rows], options: .sortedKeys)
        return .init(id: call.id, name: call.name, arguments: String(decoding: data, as: UTF8.self))
    }

    /// Validate every proposed value before any tool in a batch is executed.
    func validate(_ action: AIChatToolAction, question: String) throws {
        if action.tool == .undoSettings { return }
        guard let args = action.config else { throw AIChatToolError.invalidCall }
        if args.items.contains(where: { $0.key == "sync.historyPolicy" }),
           args.items.contains(where: { $0.key.hasPrefix("sync.history") && $0.key != "sync.historyPolicy" }) {
            throw AIChatToolError.invalidCall
        }
        for item in args.items {
            guard let field = fields[item.key], field.targets != nil || item.target == nil else { throw AIChatToolError.invalidCall }
            if action.tool == .updateSettings {
                let value = try proposed(item, field: field)
                do { try field.validate(value) }
                catch AIChatToolError.invalidCall { throw AIChatToolError.invalidSetting(field.title, field.kind.hint) }
                try AIChatModelFields.validateSource(value, for: field.key, question: question)
                if (field.create != nil || field.key.hasPrefix("ai.provider") || ["ai.defaultModel", "ai.addProvider"].contains(field.key)),
                   args.items.count > 1 { throw AIChatToolError.invalidCall }
            }
        }
    }

    private func proposed(_ item: AIConfigArguments.Item, field: AIConfigField) throws -> AIConfigValue {
        guard let value = item.reset ? field.reset : item.value else { throw AIChatToolError.invalidCall }
        if case .number = field.kind, case .int(let number) = value { return .number(Double(number)) }
        return value
    }

    func plan(_ action: AIChatToolAction, question: String, chat: AIChatSession, preflightValues: Bool = true) throws -> AIConfigPlan {
        try validate(action, question: question)
        if action.tool == .undoSettings {
            guard let undo = chat.configUndo else { throw AIChatToolError.unavailable }
            return AIConfigPlan(undo.changes.compactMap { change in
                fields[change.key].map { AIConfigPlan.Row(field: $0, proposed: change.before) }
            }, undoID: undo.recordID)
        }
        guard let args = action.config else { throw AIChatToolError.invalidCall }
        var rows: [AIConfigPlan.Row] = []
        for item in args.items {
            guard let field = fields[item.key] else { throw AIChatToolError.invalidCall }
            let value = action.tool == .updateSettings ? try proposed(item, field: field) : nil
            var row = AIConfigPlan.Row(field: field, proposed: value)
            if let targets = field.targets {
                let available = try targets()
                let module = String(item.key.prefix(while: { $0 != "." }))
                let name = item.target
                row.group = module + "\n" + (name ?? "").lowercased()
                let referencesPrevious = question.range(of: #"这个|刚才|它|该任务|该项目|该服务|同一个|上一个|\bit\b"#,
                                                        options: [.regularExpression, .caseInsensitive]) != nil
                let subject = question.components(separatedBy: "改名").first ?? question
                let quotes = subject.matches(of: #/[「“"]([^」”"]+)[」”"]/#).map { String($0.1) }
                let unquoted = subject.replacing(#/[「“"][^」”"]+[」”"]/#, with: " ")
                func mentioned(_ name: String) -> Bool {
                    guard !name.isEmpty else { return false }
                    return quotes.contains { $0.localizedCaseInsensitiveCompare(name) == .orderedSame } || unquoted.localizedCaseInsensitiveContains(name)
                }
                if let name {
                    row.choices = available.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
                    if row.choices.isEmpty, field.create != nil, value == .bool(true), mentioned(name) {
                        row.creating = name
                    } else if !mentioned(name) {
                        guard referencesPrevious && !available.contains(where: { mentioned($0.name) }) else { throw AIChatToolError.staleTarget }
                        row.choices = row.choices.filter { $0.id == chat.configTargets[module] }
                    }
                } else {
                    let matches = available.filter { mentioned($0.name) }
                    if !matches.isEmpty { row.choices = matches }
                    else if referencesPrevious, quotes.isEmpty, let id = chat.configTargets[module] {
                        guard let previous = available.first(where: { $0.id == id }) else { throw AIChatToolError.staleTarget }
                        row.choices = [previous]
                    } else {
                        row.choices = available
                        row.requiresPicker = field.key != "ai.defaultModel" && module != "archive"
                    }
                }
                if let selected = chat.generation?.pickedTargets[row.group] {
                    guard let match = row.choices.first(where: { $0.id == selected.id }),
                          selected.name == match.name, selected.version == match.version else { throw AIChatToolError.staleTarget }
                    row.choices = [match]
                    row.requiresPicker = false
                }
                if row.choices.count > 1 { row.requiresPicker = true }
                guard !row.choices.isEmpty || row.creating != nil else { throw AIChatToolError.staleTarget }
            }
            if preflightValues, value != nil, !row.requiresPicker, row.creating == nil { row.baseline = try field.read(row.choices.first?.id) }
            rows.append(row)
        }
        return AIConfigPlan(rows)
    }

    private struct Change {
        let field: AIConfigField
        var id: UUID?
        let before: AIConfigValue
        let after: AIConfigValue
        var creating: String?
        var target: AIConfigTarget?
        var risk: String?
    }

    func apply(_ plan: AIConfigPlan, action: AIChatToolAction, chat: AIChatSession, recordID: UUID,
               check: () throws -> Void) async throws -> Result {
        try check()
        if let term = action.config?.query { return Result(summary: catalog(term)) }
        guard !committing, !plan.needsSelection else { throw AIChatToolError.staleTarget }
        committing = true
        defer { committing = false }
        var changes: [Change] = []
        var skipped: [String] = []
        var summary: [String] = []
        var detail: [String] = []
        if let undoID = plan.undoID {
            guard let undo = chat.configUndo, undo.recordID == undoID else { throw AIChatToolError.staleTarget }
            for entry in undo.changes.reversed() {
                guard let field = fields[entry.key], field.risk(for: entry.targetID) == nil,
                      (try? field.read(entry.targetID)) == entry.after,
                      (try? field.validate(entry.before)) != nil else {
                    skipped.append(fields[entry.key]?.displayTitle ?? entry.key)
                    continue
                }
                let target = try field.targets?().first { $0.id == entry.targetID }
                changes.append(Change(field: field, id: entry.targetID, before: entry.after, after: entry.before, target: target))
            }
        } else {
            // Recheck all local identities at the last possible moment before the first edit.
            for row in plan.rows {
                let field = row.field, selected = plan.target(row)
                if let selected {
                    guard try field.targets?().contains(selected) == true else { throw AIChatToolError.staleTarget }
                    chat.configTargets[String(field.key.prefix(while: { $0 != "." }))] = selected.id
                    if row.requiresPicker { chat.generation?.pickedTargets[row.group] = selected }
                }
                let current: AIConfigValue = try row.creating == nil ? field.read(selected?.id) : .bool(false)
                if let baseline = row.baseline, baseline != current { throw AIChatToolError.staleTarget }
                if let value = row.proposed {
                    try field.validate(value)
                    if value != current {
                        changes.append(Change(field: field, id: selected?.id, before: current, after: value, creating: row.creating,
                                              target: selected, risk: field.risk(for: selected?.id)))
                    }
                } else {
                    summary.append("\(field.displayTitle)为\(field.display(current))")
                    if field.privateValue { detail.append("\(field.displayTitle)为\(current.label)") }
                }
            }
        }
        if action.tool == .readSettings {
            return Result(summary: Self.bounded(summary), detail: detail.isEmpty ? nil : detail.joined(separator: "\n"))
        }
        var applied: [Change] = []
        do {
            for index in changes.indices {
                var change = changes[index]
                try check()
                if let target = change.target {
                    guard try change.field.targets?().contains(target) == true,
                          change.field.risk(for: target.id) == change.risk else { throw AIChatToolError.staleTarget }
                }
                if let name = change.creating, let create = change.field.create {
                    change.id = try await create(name)
                } else {
                    guard try change.field.read(change.id) == change.before else { throw AIChatToolError.staleTarget }
                    do { try await change.field.write(change.after, change.id) }
                    catch {
                        // Some stores publish the new value before a subsequent persistence step fails.
                        if (try? change.field.read(change.id)) == change.after { applied.append(change) }
                        throw error
                    }
                }
                applied.append(change)
                guard try change.field.read(change.id) == change.after else { throw AIChatToolError.executionFailed }
                // Each field may fingerprint different dependencies of the same object.
                if let id = change.id {
                    for next in changes.indices.dropFirst(index + 1) where changes[next].id == id {
                        guard let target = try changes[next].field.targets?().first(where: { $0.id == id }) else { throw AIChatToolError.staleTarget }
                        changes[next].target = target
                    }
                    if let request = chat.generation, request.pickedTargets.values.contains(where: { $0.id == id }) {
                        let current = try change.field.targets?().first { $0.id == id }
                        for (key, target) in request.pickedTargets where target.id == id { request.pickedTargets[key] = current }
                    }
                }
            }
            for change in applied where try change.field.read(change.id) != change.after { throw AIChatToolError.executionFailed }
        } catch {
            if error is CancellationError || Task.isCancelled { throw CancellationError() }
            var restored: [String] = [], remaining: [String] = []
            for change in applied.reversed() {
                do {
                    try check()
                    guard change.risk == nil, change.field.risk(for: change.id) == nil,
                          try change.field.read(change.id) == change.after else { throw AIChatToolError.staleTarget }
                    try await change.field.write(change.before, change.id)
                    guard try change.field.read(change.id) == change.before else { throw AIChatToolError.executionFailed }
                    restored.append(change.field.displayTitle)
                } catch { remaining.append(change.field.displayTitle) }
            }
            let pending = changes.dropFirst(applied.count).map { $0.field.displayTitle }
            var lines = ["配置修改未全部完成，请核实结果。"]
            if !restored.isEmpty { lines.append("已恢复 " + restored.joined(separator: "、")) }
            if !remaining.isEmpty { lines.append("未能恢复，请核实 " + remaining.joined(separator: "、")) }
            if !pending.isEmpty { lines.append("未完成 " + pending.joined(separator: "、")) }
            return Result(summary: Self.bounded(lines), failed: true, localOnly: true)
        }
        if plan.undoID != nil { chat.configUndo = nil }
        else if !applied.isEmpty {
            let safe = applied.filter { $0.risk == nil }.map {
                AIConfigUndo.Entry(key: $0.field.key, targetID: $0.id, before: $0.before, after: $0.after)
            }
            let requestID = chat.generation?.requestID
            let earlier = requestID != nil && chat.configUndo?.requestID == requestID ? chat.configUndo?.changes ?? [] : []
            if !safe.isEmpty { chat.configUndo = .init(recordID: recordID, requestID: requestID, changes: earlier + safe) }
        }
        for change in applied {
            let field = change.field
            let verb = plan.undoID == nil ? "已更新" : "已恢复"
            if field.privateValue {
                summary.append("\(field.displayTitle)\(verb)")
                detail.append("\(field.displayTitle)\(verb)为\(change.after.label)")
            } else { summary.append("\(field.displayTitle)\(verb)为\(field.display(change.after))") }
        }
        if !skipped.isEmpty { summary.append("已跳过发生变化的设置 " + skipped.joined(separator: "、")) }
        if summary.isEmpty { summary.append("已经是该设置，无需修改。") }
        return Result(summary: Self.bounded(summary), detail: detail.isEmpty ? nil : detail.joined(separator: "\n"),
                      localOnly: plan.changesProvider)
    }

    // Retain complete entries only. A truncated list must never masquerade as a complete value.
    private static func bounded(_ lines: [String], more: String = "部分内容过长，请减少一次读取的字段。") -> String {
        var result = ""
        for line in lines {
            if result.utf8.count + line.utf8.count + 1 > 930 { return result + more }
            result += line + "\n"
        }
        return result.trimmingCharacters(in: .newlines)
    }
}
