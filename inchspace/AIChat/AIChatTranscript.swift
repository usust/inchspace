import SwiftUI

struct AIChatTranscript: View {
    let store: AIChatStore
    let chat: AIChatSession
    @State private var followsLatest = true
    @State private var hasNewContent = false
    @State private var scrolling = false
    @State private var alignmentTask: Task<Void, Never>?
    @State private var highlighted: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.pageMargin) {
                    let lookup = chat.bitwardenLookup
                    let inlineReply = lookup?.recordID != nil
                    if !chat.messages.isEmpty || chat.needsPage {
                        LazyVStack(alignment: .leading, spacing: AppTokens.pageMargin) {
                            if let error = chat.loadError {
                                AppBanner(error, severity: .error, retry: { loadOlder() })
                            } else if chat.isLoading || chat.needsPage {
                                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                            } else if chat.hasOlder {
                                Button("载入更早消息", systemImage: "chevron.up", action: loadOlder)
                                    .buttonStyle(.link).frame(maxWidth: .infinity)
                            }
                            ForEach(chat.messages.dropLast(inlineReply ? 1 : 0)) { message in
                                row(message, proxy: proxy)
                            }
                        }
                    }
                    // Scrolling a lazy row offscreen mustn't detach the active vault host
                    // or trigger another search when that row is recycled.
                    if let lookup {
                        if inlineReply, let last = chat.messages.last {
                            row(last, proxy: proxy)
                        } else {
                            AIChatBitwardenCard(lookup: lookup, chat: chat).id(lookup.id)
                        }
                    }
                    Color.clear.frame(height: 1).id("latest")
                }
                .frame(maxWidth: AppTokens.formWidth)
                .padding(.horizontal, AppTokens.pageMargin).padding(.top, AppTokens.pageMargin)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.top, for: .alignment)
            .defaultScrollAnchor(followsLatest && !scrolling ? .bottom : .top, for: .sizeChanges)
            .onScrollPhaseChange { _, phase, context in
                if phase == .idle && scrolling {
                    let value = context.geometry
                    followsLatest = value.contentSize.height - value.containerSize.height - value.contentOffset.y < 36
                    if followsLatest { hasNewContent = false }
                }
                scrolling = phase == .interacting || phase == .decelerating || phase == .tracking
            }
            .onDisappear { alignmentTask?.cancel() }
            .task(id: chat.pendingJump) {
                guard let jump = chat.pendingJump else { return }
                followsLatest = false
                alignmentTask?.cancel()
                guard let id = await store.resolveJump(jump, in: chat), !Task.isCancelled else { return }
                highlighted = id
                await Task.yield()
                guard !Task.isCancelled, chat.pendingJump == jump else { return }
                proxy.scrollTo(id, anchor: .top)
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                if !scrolling { proxy.scrollTo(id, anchor: .top) }
                chat.pendingJump = nil
            }
            .task(id: highlighted) {
                guard highlighted != nil else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                highlighted = nil
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                if chat.approval != nil { alignAfterRendering(proxy) }
            }
            .onChange(of: chat.messages.last?.id) {
                guard chat.messages.last != nil else { return }
                newContent(proxy)
            }
            .onChange(of: chat.bitwardenLookup?.id) { _, id in
                guard id != nil else { return }
                newContent(proxy)
            }
            .onChange(of: chat.messages.last?.content.utf8.count) {
                if !followsLatest || scrolling { hasNewContent = true }
            }
            .overlay(alignment: .bottom) {
                if !followsLatest {
                    Button(hasNewContent ? "有新内容" : "回到最新消息", systemImage: "arrow.down") {
                        chat.pendingJump = nil
                        highlighted = nil
                        followsLatest = true
                        hasNewContent = false
                        withAnimation(reduceMotion ? nil : AppMotion.feedback) { proxy.scrollTo("latest", anchor: .bottom) }
                    }
                    .help("回到最新消息")
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.bottom, AppTokens.rowGap)
                    .accessibilityIdentifier("aiChat.latest")
                }
            }
        }
    }

    private func newContent(_ proxy: ScrollViewProxy) {
        guard followsLatest && !scrolling else { hasNewContent = true; return }
        alignAfterRendering(proxy)
    }

    private func row(_ message: AIChatMessage, proxy: ScrollViewProxy) -> some View {
        AIChatMessageView(message: message, isLast: chat.messages.last?.id == message.id, chat: chat, store: store) {
            store.regenerate(chat)
        } didRender: {
            alignAfterRendering(proxy)
        }
        .background(Color.accentColor.opacity(highlighted == message.id ? 0.13 : 0), in: .rect(cornerRadius: AppTokens.radiusControl))
        .id(message.id)
    }

    // When reopening a conversation, earlier answers can finish rendering after the newest
    // one. Let the lazy stack lay out those changes together before aligning its bottom edge.
    private func alignAfterRendering(_ proxy: ScrollViewProxy) {
        guard followsLatest, !scrolling else { return }
        alignmentTask?.cancel()
        alignmentTask = Task {
            do { try await Task.sleep(for: .milliseconds(24)) } catch { return }
            guard followsLatest, !scrolling else { return }
            proxy.scrollTo("latest", anchor: .bottom)
        }
    }

    private func loadOlder() {
        followsLatest = false
        if let jump = chat.pendingJump, chat.loadError != nil {
            chat.loadError = nil
            chat.pendingJump = .init(sequence: jump.sequence)
            return
        }
        Task { await store.loadPage(in: chat) }
    }
}

struct AIChatMessageView: View {
    let message: AIChatMessage
    let isLast: Bool
    let chat: AIChatSession
    let store: AIChatStore
    let regenerate: () -> Void
    let didRender: () -> Void
    @State private var hovered = false

    var body: some View {
        Group {
            if message.role == .user { question }
            else { answer }
        }
        .contentShape(Rectangle()).onHover { hovered = $0 }
    }

    private var question: some View {
        HStack(alignment: .center, spacing: AppTokens.inlineGap) {
            Spacer(minLength: 28)
            AppCopyButton("复制问题", text: { message.content })
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).opacity(hovered ? 1 : 0)
            Text(verbatim: message.content).textSelection(.enabled).font(.system(size: 14)).lineSpacing(4)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.vertical, 11).padding(.horizontal, 15)
                .background(Color.accentColor.opacity(0.10), in: .rect(cornerRadius: AppTokens.radiusPanel))
        }
    }

    private var answer: some View {
        let lookup = isLast ? chat.bitwardenLookup : nil
        let records = (message.toolRecords ?? []).filter { $0.id != lookup?.recordID }
        let waiting = isLast && chat.approval != nil
        let local = message.isLocalUndo || records.contains { $0.sharing == .withheld }
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: message.isLocalBitwardenReply ? "lock.shield" : "sparkles")
                    .foregroundStyle(Color.accentColor).font(.system(size: 16, weight: .medium))
                Text(message.isLocalBitwardenReply ? "本机查询" : (local ? "本机结果" : "AI")).font(.headline)
                if message.state == .generating && !waiting {
                    ProgressView().controlSize(.mini)
                    if message.content.isEmpty && records.last?.state != .running {
                        Text("正在思考…").font(.callout).foregroundStyle(.secondary)
                    }
                }
                if message.historyTrimmed {
                    Text("本轮仅使用了最近的部分对话").font(.callout).foregroundStyle(.secondary)
                        .help("已按上下文预算保留最近的完整问答，本机仍保存全部消息。")
                }
            }
            if !records.isEmpty {
                AIChatToolHistory(records: records, files: chat.files, chat: chat, replySequence: message.sequence, store: store)
                    .onChange(of: records) { _, _ in didRender() }
                    .onAppear(perform: didRender)
            }
            if !message.content.isEmpty {
                if local { Text(verbatim: message.content).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
                else { AIChatMarkdownView(text: message.content, didRender: didRender) }
            }
            if let lookup, let recordID = lookup.recordID, message.toolRecords?.last?.id == recordID {
                AIChatBitwardenCard(lookup: lookup, chat: chat)
                    .id(lookup.id)
            }
            if let error = message.error {
                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary).font(.callout)
            }
            HStack(spacing: AppTokens.rowGap) {
                if message.state == .stopped { Text("已停止") }
                if message.state == .interrupted { Text("已中断") }
                if !message.content.isEmpty {
                    AppCopyButton("复制回答", text: { message.content }).labelStyle(.iconOnly)
                        .opacity(hovered || isLast ? 1 : 0)
                }
                if isLast && message.state != .generating && !message.isLocalBitwardenReply && !message.isLocalUndo {
                    let retry = message.state != .complete
                    Button(retry ? "重试" : "重新生成", systemImage: "arrow.clockwise", action: regenerate)
                        .help(retry ? "重试上次提问" : "替换最后一次回答")
                        .accessibilityIdentifier("aiChat.regenerate")
                }
                if let model = message.model {
                    Text(model).lineLimit(1).truncationMode(.middle).help([message.provider, model].compactMap { $0 }.joined(separator: " · "))
                }
                if message.answeredWithoutTools == true {
                    Text("未调用工具").font(.caption).fixedSize()
                        .help("模型仅生成了文字，未查询最新状态或执行操作。")
                        .accessibilityLabel("本次回答未调用应用工具")
                        .accessibilityIdentifier("aiChat.noToolCall")
                }
            }
            .font(.callout).foregroundStyle(.secondary).buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
