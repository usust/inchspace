import SwiftUI

struct AIChatTranscript: View {
    let store: AIChatStore
    let chat: AIChatSession
    @State private var followsLatest = true
    @State private var scrolling = false
    @State private var alignmentTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTokens.pageMargin) {
                    if let error = chat.loadError {
                        AppBanner(error, severity: .error, retry: { loadOlder() })
                    } else if chat.isLoading || chat.needsPage {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity)
                    } else if chat.hasOlder {
                        Button("载入更早消息", systemImage: "chevron.up", action: loadOlder)
                            .buttonStyle(.link).frame(maxWidth: .infinity)
                    }
                    ForEach(chat.messages) { message in
                        AIChatMessageView(message: message, isLast: chat.messages.last?.id == message.id, files: chat.files) {
                            store.regenerate(chat)
                        } didRender: {
                            alignAfterRendering(proxy)
                        }
                        .id(message.id)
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
                }
                scrolling = phase == .interacting || phase == .decelerating || phase == .tracking
            }
            .onDisappear { alignmentTask?.cancel() }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { _ in
                if chat.approval != nil { alignAfterRendering(proxy) }
            }
            .onChange(of: chat.messages.last?.id) {
                followsLatest = true
                proxy.scrollTo("latest", anchor: .bottom)
            }
            .overlay(alignment: .bottom) {
                if !followsLatest {
                    Button("回到最新消息", systemImage: "arrow.down") {
                        followsLatest = true
                        withAnimation(reduceMotion ? nil : AppMotion.feedback) { proxy.scrollTo("latest", anchor: .bottom) }
                    }
                    .buttonStyle(.bordered).buttonBorderShape(.capsule).padding(.bottom, AppTokens.rowGap)
                    .accessibilityIdentifier("aiChat.latest")
                }
            }
        }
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
        Task { await store.loadPage(in: chat) }
    }
}

struct AIChatMessageView: View {
    let message: AIChatMessage
    let isLast: Bool
    var files: [UUID: URL] = [:]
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
        let records = message.toolRecords ?? []
        let waiting = records.last?.state == .waiting || records.last?.sharing == .pending
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").foregroundStyle(Color.accentColor).font(.system(size: 16, weight: .medium))
                Text("AI").font(.headline)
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
                AIChatToolHistory(records: records, files: files)
                    .onChange(of: records) { _, _ in didRender() }
                    .onAppear(perform: didRender)
            }
            if message.answeredWithoutTools == true {
                Label("本次回答未调用应用工具", systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .help("模型仅生成了文字，未查询最新状态或执行操作。")
                    .accessibilityIdentifier("aiChat.noToolCall")
            }
            if !message.content.isEmpty { AIChatMarkdownView(text: message.content, didRender: didRender) }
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
                if isLast && message.state != .generating {
                    let retry = message.state != .complete
                    Button(retry ? "重试" : "重新生成", systemImage: "arrow.clockwise", action: regenerate)
                        .help(retry ? "重试上次提问" : "替换最后一次回答")
                        .accessibilityIdentifier("aiChat.regenerate")
                }
                if let model = message.model {
                    Text(model).lineLimit(1).truncationMode(.middle).help([message.provider, model].compactMap { $0 }.joined(separator: " · "))
                }
            }
            .font(.callout).foregroundStyle(.secondary).buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
