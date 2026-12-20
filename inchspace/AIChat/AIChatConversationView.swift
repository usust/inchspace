import SwiftUI

struct AIChatConversationView: View {
    let store: AIChatStore
    let chat: AIChatSession
    @ObservedObject var settings: TerminalAISettings
    let focusRequest: Int
    @State private var focused = true
    @State private var isComposing = false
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
        store.send(chat, bitwardenUnlockID: bitwarden?.unlockID)
    }

    var body: some View {
        let localLookup = bitwarden?.unlockID != nil && chat.directBitwardenSite != nil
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
                composer(localLookup: localLookup).disabled(enteringCredentials)
                if !available && !localLookup {
                    HStack(spacing: 6) {
                        Text(store.model(for: chat) == nil ? "选择模型后即可向 AI 提问。" : "服务配置已变更，请重新选择模型。")
                            .foregroundStyle(.secondary)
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
    }

    private func composer(localLookup: Bool) -> some View {
        let generating = chat.info.isGenerating
        let canSend = !isComposing && (localLookup || available) && !chat.needsPage && store.writes.error == nil
            && !chat.info.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shape = RoundedRectangle(cornerRadius: AppTokens.radiusFloating, style: .continuous)
        return VStack(spacing: AppTokens.inlineGap) {
            AIChatTextEditor(text: Binding(get: { chat.info.draft }, set: { store.updateDraft($0, in: chat) }),
                             placeholder: empty ? "输入你的问题…" : "输入问题，继续对话…", isFocused: $focused,
                             isComposing: $isComposing, onSubmit: send, onCancel: { store.stop(chat) })
                .padding(.horizontal, 6)
            HStack(spacing: AppTokens.inlineGap) {
                AIChatModelPicker(store: store, chat: chat, settings: settings, compact: true)
                AIChatAssistantToggle(chat: chat) { prompt in
                    guard !isComposing, !chat.info.isGenerating, chat.assistantEnabled else { return }
                    store.updateDraft(prompt + chat.info.draft, in: chat)
                    focused = true
                }
                Spacer(minLength: 0)
                if generating {
                    Text(chat.approval == nil ? "正在生成" : "等待确认").font(.callout).foregroundStyle(.secondary).fixedSize()
                } else if localLookup {
                    Label("仅本机", systemImage: "lock.shield").font(.caption).foregroundStyle(.secondary).fixedSize()
                        .help("这次查询由本机的 Bitwarden 处理，问题和结果不会发给模型。")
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
                .help(generating ? "停止生成（Esc）" : "发送（Return）")
                .accessibilityIdentifier(generating ? "aiChat.stop" : "aiChat.send")
                .accessibilityLabel(generating ? "停止生成" : "发送消息")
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
