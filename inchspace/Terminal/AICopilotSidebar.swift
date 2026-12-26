import AppKit
import SwiftUI

struct AICopilotSidebar: View {
    @ObservedObject var controller: TerminalAICopilotController
    @ObservedObject var conversation: TerminalAIConversation
    @ObservedObject var settings: TerminalAISettings
    let session: TerminalSession
    @State private var followsLatest = true
    @State private var isUserScrolling = false
    @FocusState private var composerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(controller: TerminalAICopilotController, session: TerminalSession) {
        self.controller = controller
        self.session = session
        self.conversation = controller.conversation(for: session.id)
        self.settings = controller.settings
    }

    private var isBusy: Bool {
        conversation.isStreaming || conversation.commandStates.values.contains(.running)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            conversationContent
            composer
        }
        .frame(maxWidth: .infinity)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AppIconTile(symbol: "sparkles", size: 32)
                VStack(alignment: .leading, spacing: 4) {
                    Text("AI 助手").font(.headline)
                    if conversation.isStreaming {
                        Text("正在回答…").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                Button {
                    conversation.newChat()
                    followsLatest = true
                    composerFocused = true
                } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.circle)
                    .help("新对话")
                    .accessibilityLabel("新对话")
            }
            HStack(spacing: 8) {
                Label(session.kind.isRemote ? remoteLabel : "本地终端", systemImage: session.kind.symbol)
                    .lineLimit(1).truncationMode(.middle)
                    .help(session.kind.isRemote ? remoteLabel : "当前本地终端会话")
                Spacer(minLength: 0)
                Menu { permissionPicker } label: {
                    Label(controller.permission(for: session.id).title, systemImage: "checkmark.shield")
                        .lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("命令授权模式")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(16)
    }

    private var conversationContent: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if conversation.messages.isEmpty { emptyState }
                    ForEach(conversation.messages) { message in
                        AIMessageView(message: message, controller: controller, conversation: conversation, session: session)
                            .id(message.id)
                    }
                    if let error = conversation.errorMessage { errorView(error) }
                    Color.clear.frame(height: 1).id("conversation-bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .padding(.bottom, followsLatest ? 0 : 40)
            }
            .onScrollPhaseChange { _, phase in
                isUserScrolling = phase == .interacting || phase == .decelerating
            }
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.containerSize.height >= geometry.contentSize.height - 64
            } action: { _, atBottom in
                if isUserScrolling { followsLatest = atBottom }
            }
            .onChange(of: conversation.messages.last?.content) { _, _ in
                if followsLatest { proxy.scrollTo("conversation-bottom", anchor: .bottom) }
            }
            .onChange(of: conversation.messages.count) { _, _ in
                if conversation.messages.last?.role == .user { followsLatest = true }
                if followsLatest { proxy.scrollTo("conversation-bottom", anchor: .bottom) }
            }
            .overlay(alignment: .bottom) {
                if !followsLatest {
                    Button("回到最新消息", systemImage: "arrow.down") {
                        followsLatest = true
                        withAnimation(reduceMotion ? nil : AppMotion.feedback) {
                            proxy.scrollTo("conversation-bottom", anchor: .bottom)
                        }
                    }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .padding(.bottom, 8)
                }
            }
            .onAppear { proxy.scrollTo("conversation-bottom", anchor: .bottom) }
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("从当前会话开始").font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            suggestion("解释最近的错误", symbol: "text.magnifyingglass")
            suggestion("检查当前环境", symbol: "slider.horizontal.3")
            suggestion("帮我生成命令", symbol: "terminal")
        }
        .padding(.vertical, 8)
    }

    private func suggestion(_ title: String, symbol: String) -> some View {
        Button {
            conversation.draft = title
            composerFocused = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: symbol).frame(width: 18).foregroundStyle(Color.accentColor)
                Text(title).font(.callout.weight(.medium))
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 40)
            .appSurface(cornerRadius: AppTokens.radiusCard)
        }
        .buttonStyle(AppCardButtonStyle())
    }

    private func errorView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("需要处理后再继续", systemImage: "exclamationmark.triangle")
                .font(.callout.weight(.medium))
            Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            HStack {
                Button("打开 AI 设置") {
                    NotificationCenter.default.post(name: .inchspaceOpenSettings, object: nil, userInfo: ["tab": SettingsTab.ai.rawValue])
                }
                if !settings.model.isEmpty {
                    Button("重试") { Task { await controller.retry(sessionID: session.id) } }
                        .disabled(isBusy)
                }
            }
            .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appSurface()
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 8) {
                contextChip
                if let selection = conversation.attachedSelection {
                    HStack(spacing: 8) {
                        Label("已附加选区 · \(max(1, selection.split(separator: "\n").count)) 行", systemImage: "text.quote")
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Button { conversation.attachedSelection = nil } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain).foregroundStyle(.secondary)
                            .accessibilityLabel("移除选择内容")
                    }
                    .font(.caption)
                    .padding(8)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl))
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .bottom)))
                }
            }
            TextField("描述你想完成的事…", text: $conversation.draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.callout)
                .lineLimit(2...6)
                .focused($composerFocused)
                .onKeyPress(phases: .down) { press in
                    guard press.key == .return else { return .ignored }
                    if press.modifiers.contains(.shift) { conversation.draft.append("\n") }
                    else { submit() }
                    return .handled
                }
                .accessibilityLabel("询问 AI")
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(settings.model.isEmpty ? "尚未选择模型" : settings.model)
                        .lineLimit(1).truncationMode(.middle)
                        .help(settings.model.isEmpty ? "在 AI 设置中选择模型" : settings.model)
                    Text("↵ 发送 · ⇧↵ 换行").foregroundStyle(.tertiary)
                }
                .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if isBusy {
                    Button { controller.stop(sessionID: session.id) } label: { Image(systemName: "stop.fill") }
                        .buttonStyle(.bordered).buttonBorderShape(.circle)
                        .keyboardShortcut(.escape, modifiers: [])
                        .help("停止生成或运行")
                        .accessibilityLabel("停止生成或运行")
                } else {
                    Button { submit() } label: { Image(systemName: "arrow.up") }
                        .buttonStyle(.bordered).buttonBorderShape(.circle)
                        .disabled(conversation.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .help("发送")
                        .accessibilityLabel("发送消息")
                }
            }
        }
        .padding(16)
        .appSurface()
        .overlay {
            RoundedRectangle(cornerRadius: AppTokens.radiusCard)
                .strokeBorder(Color.accentColor.opacity(composerFocused ? 0.6 : 0), lineWidth: 1.5)
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : AppMotion.feedback, value: composerFocused)
        .animation(reduceMotion ? nil : AppMotion.transition, value: conversation.attachedSelection != nil)
        .padding(12)
    }

    private var contextChip: some View {
        Button { settings.terminalContextEnabled.toggle() } label: {
            Label(settings.terminalContextEnabled ? "将附带会话元数据" : "会话元数据默认不发送",
                  systemImage: settings.terminalContextEnabled ? "terminal.fill" : "terminal")
                .font(.caption)
                .foregroundStyle(settings.terminalContextEnabled ? Color.accentColor : .secondary)
        }
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.small)
        .accessibilityValue(settings.terminalContextEnabled ? "已开启" : "已关闭")
        .help("默认不发送。开启后，发送问题时会附带会话类型、工作目录、用户名、主机名、上次命令和退出码；最近输出由单独开关控制")
    }

    private var remoteLabel: String {
        if case .ssh(_, let endpoint) = session.kind { return "SSH · \(endpoint)" }
        return "SSH"
    }

    @ViewBuilder private var permissionPicker: some View {
        ForEach(TerminalAICommandPermission.allCases) { mode in
            Button { controller.setPermission(mode, sessionID: session.id) } label: {
                if controller.permission(for: session.id) == mode { Label(mode.title, systemImage: "checkmark") }
                else { Text(mode.title) }
            }
        }
    }

    private func submit() {
        let question = conversation.draft
        guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isBusy else { return }
        conversation.draft = ""
        followsLatest = true
        Task { await controller.send(question, sessionID: session.id) }
    }
}

private struct AIMessageView: View {
    let message: TerminalAIMessage
    @ObservedObject var controller: TerminalAICopilotController
    @ObservedObject var conversation: TerminalAIConversation
    let session: TerminalSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(message.role == .user ? "你" : "AI 助手", systemImage: message.role == .user ? "person.crop.circle" : "sparkles")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            if message.role == .user {
                Text(message.content).font(.callout).textSelection(.enabled)
            } else if message.content.isEmpty {
                HStack(spacing: 8) {
                    if conversation.isStreaming && conversation.messages.last?.id == message.id && !message.isInterrupted {
                        ProgressView().controlSize(.small)
                        Text("正在思考…").font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(message.isInterrupted ? "已停止生成" : "未收到回答")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                ForEach(TerminalAIMarkdownBlock.parse(message.content)) { block in
                    switch block {
                    case .markdown(_, let text): markdown(text)
                    case .command(_, let command): AICommandCard(command: command, sessionID: session.id, controller: controller, conversation: conversation)
                    case .code(_, let language, let code): codeBlock(language: language, code: code)
                    }
                }
            }
            if message.isInterrupted {
                Label("回答已中断", systemImage: "pause.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appSurface()
        .overlay(alignment: .leading) {
            if message.role == .user {
                Capsule().fill(Color.accentColor.opacity(0.65))
                    .frame(width: 3, height: 22)
                    .accessibilityHidden(true)
            }
        }
    }

    private func markdown(_ value: String) -> some View {
        let attributed = (try? AttributedString(markdown: value)) ?? AttributedString(value)
        return Text(attributed).font(.callout).lineSpacing(3).textSelection(.enabled)
    }

    private func codeBlock(language: String, code: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if !language.isEmpty { Text(language).font(.caption).foregroundStyle(.secondary) }
            ScrollView(.horizontal) {
                Text(code).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: AppTokens.radiusCard, style: .continuous))
    }
}

private struct AICommandCard: View {
    let command: String
    let sessionID: UUID
    @ObservedObject var controller: TerminalAICopilotController
    @ObservedObject var conversation: TerminalAIConversation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var copied = false

    private var state: TerminalAICommandState { conversation.commandStates[command] ?? .idle }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("终端命令", systemImage: "terminal")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                status
            }
            Text(command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: AppTokens.radiusControl))
            if state == .awaitingApproval {
                VStack(alignment: .leading, spacing: 12) {
                    Label(TerminalAICommandPolicy.isHighRisk(command) ? "这是高风险命令，请确认后运行" : "AI 请求运行此命令", systemImage: "exclamationmark.shield")
                        .font(.caption).foregroundStyle(TerminalAICommandPolicy.isHighRisk(command) ? .orange : .secondary)
                    HStack {
                        Button("取消") { controller.cancelRun(command, sessionID: sessionID) }
                        Spacer()
                        Button("运行命令") { controller.runApproved(command, sessionID: sessionID) }
                            .buttonStyle(.bordered)
                    }
                }
                .transition(.opacity)
            } else {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        secondaryActions
                        Spacer(minLength: 4)
                        runButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) { secondaryActions }
                        runButton
                    }
                }
            }
            if case .failed(let message) = state {
                Text(message).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .controlSize(.small)
        .padding(12)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: AppTokens.radiusCard))
        .overlay {
            RoundedRectangle(cornerRadius: AppTokens.radiusCard).strokeBorder(.separator.opacity(0.5))
                .allowsHitTesting(false)
        }
        .animation(reduceMotion ? nil : AppMotion.transition, value: state)
        .task(id: copied) {
            guard copied else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            copied = false
        }
    }

    private var secondaryActions: some View {
        Group {
            Button(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc") { copy() }
            Button("插入", systemImage: "arrow.turn.down.right") { controller.insert(command, sessionID: sessionID) }
        }
        .buttonStyle(.bordered)
    }

    private var runButton: some View {
        Button("运行", systemImage: "play.fill") { controller.requestRun(command, sessionID: sessionID) }
            .buttonStyle(.bordered)
            .disabled(state == .running)
    }

    @ViewBuilder private var status: some View {
        switch state {
        case .idle: EmptyView()
        case .awaitingApproval: AppStatusBadge("待确认", severity: .pending)
        case .running: AppStatusBadge("运行中", severity: .inProgress)
        case .finished(let code): AppStatusBadge("退出码 \(code)", severity: code == 0 ? .success : .error)
        case .failed: AppStatusBadge("执行失败", severity: .error)
        }
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(command, forType: .string)
    }
}
