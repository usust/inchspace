import SwiftUI

struct AIChatConversationView: View {
    let store: AIChatStore
    let chat: AIChatSession
    @ObservedObject var settings: TerminalAISettings
    let focusRequest: Int
    @State private var focused = true
    @State private var isComposing = false
    @State private var choosingModel = false
    private struct QueryChoice {
        let question: String
        let model: AIChatModel?
    }
    @State private var queryChoice: QueryChoice?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(BitwardenStore.self) private var bitwarden: BitwardenStore?

    private var empty: Bool { chat.info.messageCount == 0 && chat.bitwardenLookup == nil }
    private var enteringCredentials: Bool {
        guard chat.bitwardenLookup != nil, let bitwarden else { return false }
        switch bitwarden.phase {
        case .checking, .locked, .signedOut, .signingIn: return true
        default: return false
        }
    }
    private var available: Bool {
        guard let model = store.model(for: chat) else { return false }
        return store.service?.isAvailable(model) == true
    }

    private func send() {
        guard !chat.info.isGenerating, !isComposing, !enteringCredentials else { return }
        if BitwardenChatLookup.needsChoice(chat.info.draft, assistantEnabled: chat.assistantEnabled) {
            queryChoice = QueryChoice(question: chat.info.draft, model: store.model(for: chat))
            return
        }
        store.send(chat, bitwardenUnlockID: bitwarden?.unlockID, localVaultAvailable: bitwarden != nil)
    }

    var body: some View {
        let localLookup = bitwarden != nil && chat.directBitwardenSite != nil
        let confirmLookup = BitwardenChatLookup.needsChoice(chat.info.draft, assistantEnabled: chat.assistantEnabled)
        VStack(spacing: 0) {
            if empty {
                Spacer(minLength: 12)
                Image(systemName: "sparkles")
                    .font(.system(size: 38, weight: .medium))
                    .foregroundStyle(.linearGradient(colors: [.indigo, .accentColor, .cyan], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .accessibilityHidden(true).padding(.bottom, AppTokens.cardPadding)
                Text("有什么想问的？").font(.system(size: 26, weight: .semibold))
                    .accessibilityAddTraits(.isHeader).padding(.bottom, AppTokens.pageMargin)
            } else {
                AIChatTranscript(store: store, chat: chat)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            VStack(spacing: AppTokens.rowGap) {
                if let error = chat.inputError, available {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).font(.callout)
                }
                if let approval = chat.approval {
                    AIChatApprovalCard(store: store, chat: chat, approval: approval)
                        .id(approval.id)
                }
                // Keep the editor and its undo stack alive, but leave the available height to the
                // local unlock form. Typed credentials must only go to the secure field.
                composer(localLookup: localLookup, confirmLookup: confirmLookup)
                    .disabled(enteringCredentials).accessibilityHidden(enteringCredentials)
                    .frame(height: enteringCredentials ? 0 : nil).clipped()
                if !localLookup && !confirmLookup && chat.bitwardenLookup == nil,
                   let reason = store.service?.unavailableReason(for: store.model(for: chat)) {
                    HStack(spacing: 6) {
                        Text(reason).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if settings.providerProfiles.contains(where: { AIChatModel(profile: $0) != nil }) {
                            Button("选择模型") { choosingModel = true }
                                .buttonStyle(.link).disabled(chat.toolsLocked)
                                .accessibilityIdentifier("aiChat.reselectModel")
                        }
                        Button("前往 AI 设置") { AIChatView.openSettings() }.buttonStyle(.link)
                    }.font(.callout)
                }
                if empty { suggestions.disabled(isComposing).padding(.top, 4) }
            }
            .frame(maxWidth: AppTokens.formWidth)
            .padding(.horizontal, AppTokens.pageMargin)
            .padding(.bottom, empty ? 48 : AppTokens.compactMargin)
            .layoutPriority(1)
            if empty { Spacer(minLength: 4) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(reduceMotion ? nil : AppMotion.feedback, value: empty)
        .onChange(of: focusRequest) { if chat.bitwardenLookup == nil { focused = true } }
        .onChange(of: chat.bitwardenLookup?.id) { focused = chat.bitwardenLookup?.unlockID != nil || chat.bitwardenLookup == nil }
        .onChange(of: available) { chat.inputError = nil }
        .alert("选择这次查询的处理方式", isPresented: Binding(
            get: { queryChoice != nil }, set: { if !$0 { queryChoice = nil } }), presenting: queryChoice) { request in
            Button("在本机查询") {
                guard let bitwarden else { return }
                store.lookupLocally(chat, question: request.question, unlockID: bitwarden.unlockID)
            }.disabled(bitwarden == nil).keyboardShortcut(.defaultAction)
            if let model = request.model {
                Button("发送给 \(model.providerName)") {
                    guard store.selected === chat, chat.info.draft == request.question, store.model(for: chat) == model else { return }
                    store.send(chat)
                }.disabled(!available || store.model(for: chat) != model)
            }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("本机查询会打开 Bitwarden，目标不明确时请自行输入关键词。选择模型会将这条提问发给所选服务商。")
        }
    }

    private func composer(localLookup: Bool, confirmLookup: Bool) -> some View {
        let generating = chat.info.isGenerating
        let canSend = !isComposing && (localLookup || confirmLookup || available) && !chat.needsPage && store.writes.error == nil
            && !chat.info.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shape = RoundedRectangle(cornerRadius: AppTokens.radiusFloating, style: .continuous)
        return VStack(spacing: AppTokens.inlineGap) {
            AIChatTextEditor(text: Binding(get: { chat.info.draft }, set: { store.updateDraft($0, in: chat) }),
                             placeholder: empty ? "输入你的问题…" : "输入问题，继续对话…", isFocused: $focused,
                             isComposing: $isComposing, onSubmit: send, onCancel: { store.stop(chat) })
                .padding(.horizontal, 6)
            HStack(spacing: AppTokens.inlineGap) {
                AIChatModelPicker(store: store, chat: chat, settings: settings, presented: $choosingModel)
                AIChatAssistantToggle(chat: chat) { prompt in
                    guard !isComposing, !chat.info.isGenerating, chat.assistantEnabled else { return }
                    store.updateDraft(prompt + chat.info.draft, in: chat)
                    focused = true
                }
                Spacer(minLength: 0)
                if generating {
                    Text(chat.approval == nil ? "正在生成" : "等待确认").font(.callout).foregroundStyle(.secondary).fixedSize()
                } else if localLookup {
                    Label("仅本机查询", systemImage: "lock.shield").font(.callout).foregroundStyle(.secondary).fixedSize()
                        .help("这次查询由本机的 Bitwarden 处理，问题和结果不会发给模型。")
                } else if confirmLookup {
                    Label("确认查询方式", systemImage: "lock.shield").font(.callout).foregroundStyle(.secondary).fixedSize()
                } else if available, !chat.info.draft.isEmpty, let model = store.model(for: chat) {
                    HStack(spacing: AppTokens.inlineGap) {
                        Text("发送至 \(model.providerName)").lineLimit(1).truncationMode(.middle)
                            .help("\(model.providerName) · \(model.address)")
                        if focused {
                            ViewThatFits(in: .horizontal) {
                                Text("⇧↩ 换行").foregroundStyle(.tertiary).fixedSize()
                                EmptyView()
                            }
                        }
                    }.font(.callout).foregroundStyle(.secondary)
                } else if focused {
                    Text("⇧↩ 换行").font(.caption).foregroundStyle(.tertiary).fixedSize()
                }
                Button {
                    if generating { store.stop(chat) }
                    else if !isComposing { send() }
                    focused = true
                } label: {
                    Image(systemName: generating ? "stop.fill" : "arrow.up")
                        .font(.system(size: generating ? 12 : 16, weight: .bold))
                        .frame(width: 32, height: 32)
                        .foregroundStyle(generating || canSend ? Color.white : Color.secondary)
                        .background(generating || canSend ? Color.accentColor : AppTokens.surfaceHover, in: Circle())
                }
                .buttonStyle(.plain).disabled(!generating && !canSend)
                .help(generating ? "停止生成（Esc）" : localLookup ? "在本机查询（Return）" : "发送（Return） · 换行（⇧↩）")
                .accessibilityIdentifier(generating ? "aiChat.stop" : "aiChat.send")
                .accessibilityLabel(generating ? "停止生成" : localLookup ? "在本机查询" : "发送消息")
            }
        }
        .padding(AppTokens.rowGap)
        .background(AppTokens.surfaceCard, in: shape)
        .overlay {
            shape.strokeBorder(focused ? Color.accentColor.opacity(contrast == .increased ? 0.9 : 0.45) : AppTokens.separator,
                               lineWidth: contrast == .increased ? 1.5 : 1).allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.05), radius: 8, y: 3)
    }

    private typealias Prompt = (title: String, icon: String, text: String)

    private static let prompts: [Prompt] = [
        ("解释代码", "chevron.left.forwardslash.chevron.right", "帮我解释这段代码：\n"),
        ("分析报错", "text.magnifyingglass", "帮我分析以下错误日志，并给出排查步骤：\n"),
        ("润色文字", "pencil.line", "帮我优化这段文字，保留原意：\n"),
        ("翻译文本", "translate", "帮我翻译以下内容：\n"),
        ("开发方案", "list.bullet.rectangle", "帮我制定一份开发方案，需求如下：\n")
    ]

    private static let assistantPrompts: [Prompt] = [
        ("查询任务", AIChatTool.tasks.destination.systemImage, AIChatTool.tasks.example),
        ("同步状态", AIChatTool.syncStatus.destination.systemImage, AIChatTool.syncStatus.example),
        ("端口占用", AIChatTool.port.destination.systemImage, AIChatTool.port.example)
    ] + prompts.prefix(3)

    @ViewBuilder private var suggestions: some View {
        let items = chat.assistantEnabled ? Self.assistantPrompts : Self.prompts
        ViewThatFits(in: .horizontal) {
            suggestionRow(items[...])
            suggestionRows(items, columns: 3)
            suggestionRows(items, columns: 2)
            suggestionRows(items, columns: 1)
        }
    }

    private func suggestionRows(_ items: [Prompt], columns: Int) -> some View {
        VStack(spacing: AppTokens.inlineGap) {
            ForEach(Array(stride(from: 0, to: items.count, by: columns)), id: \.self) { start in
                suggestionRow(items.dropFirst(start).prefix(columns))
            }
        }
    }

    private func suggestionRow(_ items: ArraySlice<Prompt>) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            ForEach(items.indices, id: \.self) { index in
                let (title, icon, prompt) = items[index]
                Button {
                    guard !isComposing else { return }
                    store.updateDraft(prompt + chat.info.draft, in: chat)
                    focused = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: icon)
                        Text(title)
                    }
                    .font(.callout).foregroundStyle(.secondary)
                    .padding(.horizontal, 10).frame(height: 30)
                    .background(AppTokens.surfaceInset, in: Capsule())
                }
                .buttonStyle(.plain).help(prompt).accessibilityIdentifier("aiChat.prompt.\(index)")
            }
        }.fixedSize()
    }
}
