import SwiftUI

struct AIChatModelPicker: View {
    let store: AIChatStore
    let chat: AIChatSession
    @ObservedObject var settings: TerminalAISettings
    @Binding var presented: Bool
    @State private var hovered = false
    @State private var pending: AIChatModel?

    var body: some View {
        let model = store.model(for: chat)
        Button {
            presented.toggle()
        } label: {
            HStack(spacing: 6) {
                if let model {
                    Image(systemName: model.isLocal ? "desktopcomputer" : "cloud")
                        .foregroundStyle(.secondary)
                    Text(model.name).fontWeight(.medium).truncationMode(.middle)
                } else {
                    Image(systemName: "cpu")
                    Text("选择模型")
                }
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
            }
            .font(.callout).lineLimit(1)
            .padding(.horizontal, 8).frame(height: 28)
            .background(hovered || presented ? AppTokens.surfaceHover : .clear, in: .rect(cornerRadius: AppTokens.radiusControl))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovered = $0 }
        .disabled(chat.toolsLocked)
        .onChange(of: chat.toolsLocked) { _, locked in
            if locked { presented = false; pending = nil }
        }
        .frame(maxWidth: 232, alignment: .leading)
        .help(model.map { "\($0.label) · \($0.name)\n\($0.address)" } ?? "选择模型")
        .accessibilityIdentifier("aiChat.inputModel")
        .popover(isPresented: $presented, arrowEdge: .top) {
            AIChatModelList(store: store, chat: chat, settings: settings, close: { presented = false }) { model in
                presented = false
                pending = model
            }
            .buttonStyle(.automatic).labelStyle(.titleAndIcon).font(.body)
        }
        // The confirmation belongs to the workspace window, independent of the transient popover.
        .alert("将对话历史发给另一服务？", isPresented: Binding(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { destination in
            Button("携带历史并切换") {
                if store.choose(destination, in: chat, sharingHistory: true) == .unavailable {
                    chat.inputError = AIChatError.unavailableModel.localizedDescription
                }
            }
            Button("另开空白对话") {
                guard store.selected === chat, store.service?.isAvailable(destination) == true else {
                    chat.inputError = AIChatError.unavailableModel.localizedDescription
                    return
                }
                store.newChat(model: destination)
            }
            Button("取消", role: .cancel) {}
        } message: { destination in
            Text("目标为 \(destination.label) · \(destination.name)\n\(destination.address)\n\n继续提问或重新生成时，将发送本次问题和预算内最近的完整问答（当前最多 \(chat.info.messageCount / 2) 轮）。另开对话不会携带任何历史。")
        }
    }
}

private struct AIChatModelList: View {
    let store: AIChatStore
    let chat: AIChatSession
    @ObservedObject var settings: TerminalAISettings
    let close: () -> Void
    let confirm: (AIChatModel) -> Void
    @State private var expandedID: String?
    @State private var filter = ""

    private var providers: [TerminalAIProviderProfile] {
        settings.providerProfiles.filter { AIChatModel(profile: $0) != nil }
    }

    private var listHeight: CGFloat {
        if expandedID != nil { return 266 }
        let extra = store.model(for: chat).map { current in
            providers.contains { $0.id == current.providerID && $0.configuration.model != current.name }
        } ?? false
        return min(232, CGFloat(providers.count) * 64 + (extra ? 38 : 0))
    }

    var body: some View {
        let current = store.model(for: chat)
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Text("选择模型").font(.headline)
                Spacer()
                Text("仅用于此对话").font(.callout).foregroundStyle(.secondary)
            }
            if providers.isEmpty {
                Text("尚未配置模型。请先在 AI 设置中添加或启用服务商。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                        ForEach(providers) { profile in
                            if let model = AIChatModel(profile: profile) {
                                let expanded = expandedID == profile.id
                                HStack(spacing: 6) {
                                    Text(model.providerName).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                                        .lineLimit(1).help(model.address)
                                    Spacer()
                                    Button(expanded ? "收起" : "更多模型") {
                                        filter = ""
                                        expandedID = expanded ? nil : profile.id
                                    }.buttonStyle(.link).font(.callout)
                                }
                                modelButton(model, current: current)
                                if let current, current.sharesProfile(with: model),
                                   current.name != model.name { modelButton(current, current: current) }
                                if expanded {
                                    AIChatProviderModels(service: AIChatService(settings: settings), profile: profile,
                                                         model: model, current: current, filter: $filter, choose: choose)
                                        .id(model.address)
                                }
                            }
                        }
                    }
                }
                .frame(height: listHeight)
                if let current, store.service?.isAvailable(current) == true {
                    Divider()
                    Picker("上下文预算", selection: Binding(get: { current.contextWindow }, set: { size in
                        var adjusted = current
                        adjusted.contextWindow = size
                        choose(adjusted, false)
                    })) {
                        ForEach([1, 2, 4, 8, 16, 32, 64, 128, 256], id: \.self) { size in
                            Text("\(size)K").tag(size * 1024)
                        }
                    }
                    .help("按模型可用的上下文长度估算，预留回答空间。只影响本地历史裁剪，不会更改服务端配置。")
                }
            }
            Divider()
            Button("管理 AI 服务商…", systemImage: "gearshape") {
                close()
                AIChatView.openSettings()
            }.buttonStyle(.link)
        }
        .padding(AppTokens.cardPadding).frame(width: 340)
    }

    private func modelButton(_ model: AIChatModel, current: AIChatModel?) -> some View {
        let selected = current?.sharesDestination(with: model) == true && current?.name == model.name
        return Button {
            choose(selected ? (current ?? model) : model, true)
        } label: {
            HStack {
                Text(model.name).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                AIChatLocation(model: model)
                if selected { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
            }
            .padding(.horizontal, 8).frame(height: 30).contentShape(Rectangle())
            .background(selected ? Color.accentColor.opacity(0.10) : AppTokens.surfaceInset,
                        in: .rect(cornerRadius: AppTokens.radiusControl))
        }.buttonStyle(.plain).help(model.name)
    }

    private func choose(_ model: AIChatModel, _ dismiss: Bool) {
        switch store.choose(model, in: chat) {
        case .needsConfirmation: confirm(model)
        case .applied: if dismiss { close() }
        case .unavailable: chat.inputError = AIChatError.unavailableModel.localizedDescription; close()
        }
    }
}

/// Only contact a service for model discovery when the user expands that service.
private struct AIChatProviderModels: View {
    let service: AIChatService
    let profile: TerminalAIProviderProfile
    let model: AIChatModel
    let current: AIChatModel?
    @Binding var filter: String
    let choose: (AIChatModel, Bool) -> Void
    @State private var models: [String] = []
    @State private var error: String?
    @State private var loading = true
    @State private var refresh = 0

    var body: some View {
        HStack {
            TextField("搜索或输入模型 ID", text: $filter).textFieldStyle(.roundedBorder).onSubmit { select(filter) }
            Button("使用") { select(filter) }.disabled(filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            Button("刷新", systemImage: "arrow.clockwise") { refresh += 1 }.labelStyle(.iconOnly).disabled(loading)
        }
        .task(id: refresh) {
            loading = true
            error = nil
            do { models = try await service.fetchModels(for: model) }
            catch {
                if Task.isCancelled { return }
                self.error = AIChatService.errorMessage(error, for: model)
            }
            loading = false
        }
        if loading { ProgressView("正在获取模型…").controlSize(.small) }
        if let error { Text(error).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
        ForEach(models.filter { name in
            name != model.name && !(current?.sharesProfile(with: model) == true && current?.name == name)
                && (filter.isEmpty || name.localizedCaseInsensitiveContains(filter))
        }, id: \.self) { name in
            if let value = AIChatModel(profile: profile, model: name) {
                Button { choose(value, true) } label: {
                    HStack {
                        Text(name).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        AIChatLocation(model: value)
                    }
                    .padding(.horizontal, 8).frame(minHeight: 26).contentShape(Rectangle())
                }.buttonStyle(.plain).help(name)
            }
        }
    }

    private func select(_ name: String) {
        if let value = AIChatModel(profile: profile, model: name) { choose(value, true) }
    }
}

private struct AIChatLocation: View {
    let model: AIChatModel

    var body: some View {
        Label(model.isLocal ? "本地" : "远程", systemImage: model.isLocal ? "desktopcomputer" : "cloud")
            .fixedSize().font(.caption).foregroundStyle(.secondary)
    }
}
