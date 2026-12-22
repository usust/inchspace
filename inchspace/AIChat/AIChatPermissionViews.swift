import SwiftUI

struct AIChatPermissionSettings: View {
    @ObservedObject var settings: TerminalAISettings
    private var permissions: AIChatPermissions { settings.chatPermissions }
    private var model: AIChatModel? { AIChatService(settings: settings).activeModel }

    var body: some View {
        Section("智能助手权限") {
            Picker("使用内置工具", selection: Binding(get: { permissions.mode }, set: { mode in
                if mode == .automatic { permissions.configure(manage: true, share: false, for: model) }
                else if mode == .ask { permissions.askEveryTime() }
            })) {
                if permissions.mode == .undecided { Text("首次使用时选择").tag(AIChatPermissions.Mode.undecided) }
                Text("自动管理（推荐）").tag(AIChatPermissions.Mode.automatic)
                Text("每次询问").tag(AIChatPermissions.Mode.ask)
            }
            .accessibilityIdentifier("aiChat.permissions.mode")
            if permissions.mode == .automatic {
                Toggle("自动查询状态和修改常规应用配置", isOn: Binding(get: { permissions.manages }, set: { enabled in
                    permissions.configure(manage: enabled, share: model.map { permissions.sharing(for: $0) == .automatic } ?? false, for: model)
                }))
                if let model {
                    Toggle("向此服务自动发送必要的脱敏结果", isOn: Binding(get: { permissions.sharing(for: model) == .automatic }, set: {
                        permissions.configure(manage: permissions.manages, share: $0, for: model)
                    }))
                    Text(verbatim: "\(model.label) · \(model.address)").textSelection(.enabled)
                    Text("关闭分享后，工具结果只在本机展示。普通提问和相关对话历史仍会发送给所选模型。")
                } else { Text("启用模型服务后，可单独设置是否分享工具结果。") }
                let others = permissions.grants.filter { $0.destination != model.map(AIChatPermissions.Destination.init) }
                if !others.isEmpty {
                    DisclosureGroup("其他服务的分享设置（\(others.count)）") {
                        ForEach(others, id: \.destination) { grant in
                            let destination = grant.destination
                            let name = settings.providerProfiles.first { $0.id == destination.profile }?.name ?? destination.service
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(verbatim: "\(name) · \(destination.local ? "本地" : "远程") · \(grant.share ? "允许分享" : "仅本机")")
                                    Text(verbatim: destination.address).foregroundStyle(.secondary).textSelection(.enabled)
                                }
                                Spacer()
                                Button("清除选择") { permissions.forget(destination) }.buttonStyle(.link)
                            }
                        }
                    }
                }
                Text("选择对所有对话生效，重启后保留。运行命令、覆盖文件、切换服务等重要操作仍需确认。")
                Button("撤销全部授权并改为每次询问") { permissions.askEveryTime() }.buttonStyle(.link)
                    .accessibilityIdentifier("aiChat.permissions.revoke")
            } else {
                Text("智能助手只在启用时使用内置工具。可在这里设置自动管理范围与结果分享方式。")
            }
        }
        .font(.callout)
    }
}

struct AIChatPermissionChoice: View {
    let store: AIChatStore
    let chat: AIChatSession
    @Bindable var approval: AIChatApproval
    let ready: Bool
    private var initial: Bool { store.service?.settings.chatPermissions.mode == .undecided }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            Label(initial ? "智能助手权限" : "向这个服务分享工具结果？", systemImage: "checkmark.shield").font(.headline)
            Text(verbatim: "\(approval.model.label) · \(approval.model.name) · \(approval.model.address)")
                .lineLimit(2).textSelection(.enabled)
            if initial {
                Toggle("允许自动查询状态、修改常规配置", isOn: $approval.manage)
            }
            Toggle("允许向此服务发送必要的脱敏结果", isOn: $approval.share)
            Text("关闭分享后，结果只在本机展示。提问和相关历史仍会发送。授权跨对话和重启保留，可在「设置 → AI」撤销。高风险操作仍需确认。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("取消") { store.respond(to: approval, in: chat, allow: false) }
                Spacer(minLength: 0)
                if initial {
                    Button("保留每次询问") { store.setPermissions(approval, in: chat, automatic: false) }
                        .accessibilityIdentifier("aiChat.permissions.ask")
                }
                Button(initial ? "开启自动管理" : "保存并继续") { store.setPermissions(approval, in: chat, automatic: true) }
                    .buttonStyle(.borderedProminent).disabled(!ready)
                    .accessibilityIdentifier("aiChat.permissions.automatic")
            }.buttonStyle(.bordered)
        }
        .accessibilityIdentifier("aiChat.permissions.choice")
    }
}

struct AIChatConfigurationPreview: View {
    @Bindable var plan: AIConfigPlan
    let picked: () -> Void
    var body: some View {
        ForEach(Array(plan.rows.enumerated()), id: \.offset) { index, row in
            let target = plan.target(row)
            if row.requiresPicker && !plan.rows.prefix(index).contains(where: { $0.group == row.group }) {
                Picker("选择目标", selection: Binding<UUID?>(get: { plan.selection[row.group] }, set: {
                    plan.selection[row.group] = $0
                    picked()
                })) {
                    Text("请选择…").tag(UUID?.none)
                    ForEach(row.choices) { option in
                        Text(verbatim: option.name + " · " + option.detail).tag(Optional(option.id))
                    }
                }.accessibilityIdentifier("aiChat.config.target")
            }
            if let target {
                Text(verbatim: "\(target.name) · \(target.detail)").textSelection(.enabled)
            }
            if let name = row.creating { Text(verbatim: "新建「\(name)」") }
            if let proposed = row.proposed {
                Text(verbatim: "\(row.field.title) → \(TerminalAISecretRedactor.redact(proposed.label))").fontWeight(.medium)
                if let risk = row.field.risk(for: target?.id) { Text(risk).foregroundStyle(.secondary) }
            } else { Text(row.field.title) }
        }
    }
}
