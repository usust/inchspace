import AppKit
import Network
import SwiftUI

struct ServerEditorPresentation: Identifiable {
    let id = UUID()
    let server: Server?
    let virtualMachines: [XenServerDraft]
    let macDraft: Server?
    private(set) var defaultAuthentication: ServerAuthentication = .sshKey

    init(server: Server? = nil) {
        self.server = server
        virtualMachines = []
        macDraft = nil
    }

    init(virtualMachines: [XenServerDraft]) {
        server = nil
        self.virtualMachines = virtualMachines
        macDraft = nil
    }

    init(macName: String, host: String, publicSSHPort: Int? = nil) {
        server = nil
        virtualMachines = []
        macDraft = Server(name: macName, host: host, user: "", port: publicSSHPort ?? 22, credentialID: UUID(),
                          operatingSystem: .macOS, skipsAutomaticChecks: true)
        defaultAuthentication = publicSSHPort == nil ? .password : .sshKey
    }
}

struct ServerEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let manager: ServerManager
    var presentation = ServerEditorPresentation()
    var dependencies = ServerDependencies()
    let onSave: (Set<UUID>) -> Void
    @State private var index = 0
    @State private var savedIDs = Set<UUID>()

    var body: some View {
        ServerEditorForm(manager: manager, presentation: presentation, index: index,
                         dependencies: dependencies, finish: finish, advance: advance)
            // Each VM needs fresh form state, including the password and key bookmark.
            .id(index)
    }

    private func advance(_ server: Server?) {
        if let server { savedIDs.insert(server.id) }
        if index + 1 < presentation.virtualMachines.count { index += 1 }
        else { finish() }
    }

    private func finish() {
        if !savedIDs.isEmpty { onSave(savedIDs) }
        dismiss()
    }
}

private struct ServerEditorForm: View {
    enum Step: Int, CaseIterable {
        case basic
        case authentication
        case advanced

        var title: String {
            switch self {
            case .basic: "基础信息"
            case .authentication: "认证"
            case .advanced: "高级配置"
            }
        }

    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var manager: ServerManager
    let originalServer: Server?
    let virtualMachine: XenServerDraft?
    let isMacLogin: Bool
    let index: Int
    let count: Int
    let dependencies: ServerDependencies
    let finish: () -> Void
    let advance: (Server?) -> Void

    @State private var step: Step = .basic
    @State private var server: Server
    @State private var credential: SSHCredential
    @State private var password = ""
    @State private var usesEmptyPassword = false
    @State private var tagText = ""
    @State private var errorMessage: String?
    @State private var changeReview: ServerImpactReview?
    @State private var confirmedChange = false

    private var duplicate: Server? {
        if isMacLogin {
            return MacLinkDevice(host: server.host).logins(in: manager).first {
                $0.port == server.port && $0.user == server.user
            }
        }
        guard virtualMachine != nil else { return nil }
        let user = server.user.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty, !host.isEmpty else { return nil }
        let ipv6 = host.contains(":") ? IPv6Address(host) : nil
        return manager.servers.first { existing in
            guard existing.user == user, existing.port == server.port, existing.jumpHostID == server.jumpHostID else { return false }
            if let ipv6 { return IPv6Address(existing.host) == ipv6 }
            return existing.host.caseInsensitiveCompare(host) == .orderedSame
        }
    }

    init(manager: ServerManager, presentation: ServerEditorPresentation, index: Int,
         dependencies: ServerDependencies, finish: @escaping () -> Void, advance: @escaping (Server?) -> Void) {
        self.manager = manager
        self.dependencies = dependencies
        self.finish = finish
        self.advance = advance
        self.index = index
        count = presentation.virtualMachines.count
        let vm = presentation.virtualMachines.isEmpty ? nil : presentation.virtualMachines[index]
        virtualMachine = vm
        let server = presentation.server
        originalServer = server
        isMacLogin = presentation.macDraft != nil
        let draft = server ?? presentation.macDraft ?? Server(name: vm?.name ?? "", host: vm?.addresses.first ?? "", user: "", credentialID: UUID())
        _server = State(initialValue: draft)
        _credential = State(initialValue: server.flatMap(manager.credential) ?? SSHCredential(
            id: draft.credentialID, serverID: draft.id, authentication: presentation.defaultAuthentication))
        _tagText = State(initialValue: server.map { manager.tags(for: $0).map(\.name).joined(separator: ", ") } ?? "")
    }

    var body: some View {
        VStack(spacing: 0) {
            if isMacLogin {
                macLoginForm
            } else {
                header
                formContent
            }
            if let duplicate {
                let notice = isMacLogin ? "已保存同一登录。如需更换凭据，请在「服务器」中编辑。" : "服务器列表中已有相同连接“\(duplicate.name)”。"
                AppBanner(notice, severity: .info, actionTitle: "使用已有连接") {
                    advance(duplicate)
                }.lineLimit(2).padding([.horizontal, .bottom], AppTokens.compactMargin)
            }
            if let errorMessage {
                AppBanner(errorMessage, severity: .error).padding([.horizontal, .bottom], AppTokens.compactMargin)
            }
            Divider().opacity(0.5)
            footer
        }
        .frame(width: AppTokens.sheetWide, height: 515)
        .sheet(item: $changeReview, onDismiss: {
            guard confirmedChange else { return }
            confirmedChange = false
            commit()
        }) { review in
            // Never navigate away from an unsaved server draft, including credential fields.
            ServerImpactSheet(review: review, servers: manager.servers, dependencies: dependencies) {
                confirmedChange = true
                changeReview = nil
            }
        }
    }

    private var macLoginForm: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                AppFeatureTitle("添加 Mac 登录", subtitle: "\(server.name) · \(server.host) · SSH 端口 \(server.port)", tool: .servers)
                    .textSelection(.enabled)
                Text("请在对方 Mac 的「共享」中开启「远程登录」并允许此账户。此账户也能登录 SSH 终端，访问范围由账户权限决定。")
                    .font(.callout).foregroundStyle(.secondary)
                field("对方 Mac 的短用户名") { TextField("例如 alex", text: $server.user) }
                authenticationForm
                Text("登录信息会加入「服务器」，密码存入本机钥匙串。保存后不会自动连接或定时检测。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .padding(AppTokens.compactMargin)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var header: some View {
        HStack {
            if let virtualMachine {
                let progress = count > 1 ? "\(index + 1) / \(count) · " : ""
                AppFeatureTitle("保存到服务器列表", subtitle: progress + virtualMachine.name, subtitleLineLimit: 1, tool: .servers)
            } else {
                AppFeatureTitle(originalServer == nil ? "添加服务器" : "编辑服务器", tool: .servers)
            }
            Spacer(minLength: 12)
            Picker("设置步骤", selection: Binding(
                get: { step },
                set: { if canMove(to: $0) { step = $0 } }
            )) {
                ForEach(Step.allCases, id: \.rawValue) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.top, AppTokens.compactMargin)
    }

    @ViewBuilder
    private var formContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                switch step {
                case .basic: basicForm
                case .authentication: authenticationForm
                case .advanced: advancedForm
                }
            }
            .padding(AppTokens.compactMargin)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var basicForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            editorTitle("基础信息", detail: "用于识别和连接这台远程服务器。")
            field("名称") { TextField("例如：Ubuntu Server", text: $server.name) }
            field("服务器地址") {
                HStack {
                    TextField("IP 地址或域名", text: $server.host)
                    if let virtualMachine, virtualMachine.addresses.count > 1 {
                        Menu("选择 IP") {
                            ForEach(virtualMachine.addresses, id: \.self) { address in
                                Button(address) { server.host = address }
                            }
                        }.fixedSize().help("从虚拟机上报的地址中选择")
                    }
                }
                if let virtualMachine {
                    Text(virtualMachine.addresses.isEmpty
                         ? "虚拟机未上报可用 IP，请手动填写 SSH 地址。"
                         : "请核对虚拟机的 SSH 地址。保存后，地址不会随 Xen 自动更新。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 16) {
                field(virtualMachine == nil ? "用户名" : "虚拟机 SSH 用户名") { TextField("root", text: $server.user) }
                field("端口") { TextField("22", value: $server.port, format: .number.grouping(.never)).frame(width: 90) }
            }
        }
    }

    private var authenticationForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            editorTitle("认证方式", detail: "密码安全存入 macOS 钥匙串，私钥仅保存访问授权。")
            Picker("认证方式", selection: $credential.authentication) {
                ForEach(ServerAuthentication.allCases) { method in
                    Label(method.title, systemImage: method.symbol).tag(method)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: credential.authentication) { _, _ in errorMessage = nil }

            Group {
                switch credential.authentication {
                case .sshKey:
                    VStack(alignment: .leading, spacing: 12) {
                        Text("SSH 私钥").font(.subheadline.weight(.medium))
                        HStack {
                            Image(systemName: "key.horizontal").foregroundStyle(Color.accentColor)
                            Text(credential.keyPath.isEmpty ? "尚未选择私钥" : URL(fileURLWithPath: credential.keyPath).lastPathComponent)
                                .foregroundStyle(credential.keyPath.isEmpty ? .secondary : .primary)
                                .lineLimit(1)
                            Spacer()
                            Button("选择…", action: selectKey).buttonStyle(WorkspaceOutlineButtonStyle())
                        }
                        .padding(12)
                        .appSurface()
                    }
                case .password:
                    field("密码") {
                        RevealablePasswordField(
                            isMacLogin ? "对方 Mac 的登录密码" : (originalServer == nil ? "服务器登录密码（可留空）" : "留空以保留当前密码"),
                            text: $password
                        )
                        .disabled(usesEmptyPassword)
                        if originalServer != nil {
                            Toggle("使用空密码", isOn: $usesEmptyPassword)
                        }
                    }
                case .agent:
                    Label("使用系统 SSH Agent", systemImage: "checkmark.shield")
                        .font(.callout).foregroundStyle(.secondary)
                        .help("连接时使用当前用户的 ssh-agent 和已加载密钥。")
                        .padding(16)
                        .appSurface()
                }
            }
            .transition(.opacity.combined(with: .move(edge: .trailing)))
        }
    }

    private var advancedForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            editorTitle("高级配置", detail: "按网络环境补充组织、连接策略与备注。")
            Picker("服务器分组", selection: $server.groupID) {
                Text("未分组").tag(UUID?.none)
                ForEach(manager.groups) { group in Text(group.name).tag(Optional(group.id)) }
            }
            Picker("跳板机", selection: $server.jumpHostID) {
                Text("不使用").tag(UUID?.none)
                ForEach(manager.servers.filter { $0.id != server.id }) { item in Text(item.name).tag(Optional(item.id)) }
            }
            HStack(spacing: 16) {
                field("连接超时（秒）") { TextField("8", value: $server.connectionTimeout, format: .number) }
                field("Keep Alive（秒）") { TextField("60", value: $server.keepAliveInterval, format: .number) }
            }
            field("标签") {
                TextField("Linux, Docker, 生产", text: $tagText)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("备注").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $server.notes)
                    .font(.body)
                    .frame(minHeight: 78)
                    .padding(8)
                    .background(AppTokens.surfaceInset, in: RoundedRectangle(cornerRadius: AppTokens.radiusControl))
            }
        }
    }

    private var saveTitle: String {
        if originalServer != nil { return "保存更改" }
        if isMacLogin { return "保存登录" }
        if duplicate != nil { return "另存为新服务器" }
        return index + 1 < count ? "保存并继续" : "添加服务器"
    }

    private var footer: some View {
        HStack {
            Button(index == 0 ? "取消" : "结束添加", action: finish)
                .keyboardShortcut(.cancelAction)
            if count > 1 { Button("跳过此台") { advance(nil) } }
            Spacer()
            if !isMacLogin && step.rawValue > 0 {
                Button("上一步") { withAnimation(reduceMotion ? nil : AppMotion.feedback) { step = Step(rawValue: step.rawValue - 1)! } }
            }
            if !isMacLogin && (step == .basic || (step == .authentication && virtualMachine == nil)) {
                Button("下一步") {
                    guard validateCurrentStep() else { return }
                    withAnimation(reduceMotion ? nil : AppMotion.feedback) { step = Step(rawValue: step.rawValue + 1)! }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            } else {
                if !isMacLogin && step == .authentication {
                    Button("高级配置") { if validateCurrentStep() { step = .advanced } }
                }
                Button(saveTitle, action: save)
                    .disabled(isMacLogin && duplicate != nil)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(.horizontal, AppTokens.compactMargin)
        .frame(height: 62)
    }

    private func editorTitle(_ title: String, detail: String) -> some View {
        Text(title)
            .font(AppTokens.sectionTitle)
            .help(detail)
    }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.body.weight(.medium))
            content().textFieldStyle(.roundedBorder)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func canMove(to target: Step) -> Bool {
        if target.rawValue <= step.rawValue { return true }
        return validateCurrentStep()
    }

    private func validateCurrentStep() -> Bool {
        errorMessage = nil
        switch step {
        case .basic:
            if isMacLogin && !Server.isValidMacLoginUser(server.user) {
                errorMessage = "请填写短用户名，可用英文字母、数字、点、下划线和连字符，不能以点或连字符开头。"
                return false
            }
            server.host = server.host.trimmingCharacters(in: .whitespacesAndNewlines)
            server.user = server.user.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !server.name.trimmingCharacters(in: .whitespaces).isEmpty,
                  !server.host.trimmingCharacters(in: .whitespaces).isEmpty,
                  !server.user.trimmingCharacters(in: .whitespaces).isEmpty,
                  (1...65535).contains(server.port) else {
                errorMessage = "请填写名称、地址、用户名和有效端口。"
                return false
            }
        case .authentication:
            if isMacLogin && credential.authentication == .password && password.isEmpty {
                errorMessage = "请填写对方 Mac 的登录密码，或选择其他认证方式。"
                return false
            }
            if credential.authentication == .sshKey && credential.keyPath.isEmpty {
                errorMessage = "请选择用于登录的 SSH 私钥。"
                return false
            }
        case .advanced:
            guard (1...120).contains(server.connectionTimeout), (0...3600).contains(server.keepAliveInterval) else {
                errorMessage = "连接超时应为 1–120 秒，Keep Alive 应为 0–3600 秒。"
                return false
            }
        }
        return true
    }

    private func selectKey() {
        let panel = NSOpenPanel()
        panel.title = "选择 SSH 私钥"
        panel.prompt = "选择"
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                credential.keyPath = url.path
                credential.keyBookmark = try SecurityScopedBookmarkService.makeBookmark(for: url)
            } catch { errorMessage = error.localizedDescription }
        }
    }

    private func save() {
        guard !isMacLogin || duplicate == nil else { return }
        guard validateAllSteps() else { return }
        if let originalServer, originalServer.savedConnection(in: [server]) == nil,
           !dependencies.impact(of: [originalServer], in: manager.servers).isEmpty {
            changeReview = ServerImpactReview(targets: [originalServer], action: .change(server))
            return
        }
        commit()
    }

    private func commit() {
        server.updatedAt = Date()
        credential.serverID = server.id
        let names = tagText.split(separator: ",").map(String.init)
        let wasPasswordAuthentication = originalServer.flatMap(manager.credential)?.authentication == .password
        let updatedPassword: String? = usesEmptyPassword ? "" : (password.isEmpty && wasPasswordAuthentication ? nil : password)
        do {
            let saved = try manager.saveServer(server, credential: credential, password: updatedPassword,
                                               adding: originalServer == nil, tagNames: names)
            advance(saved)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func validateAllSteps() -> Bool {
        let current = step
        for item in Step.allCases {
            step = item
            if !validateCurrentStep() { return false }
        }
        step = current
        return true
    }
}

struct RevealablePasswordField: View {
    let title: String
    @Binding var text: String
    private let prompt: String?
    @State private var showsPassword = false

    init(_ title: String, text: Binding<String>, prompt: String? = nil) {
        self.title = title
        _text = text
        self.prompt = prompt
    }

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if showsPassword {
                    TextField(title, text: $text, prompt: prompt.map(Text.init))
                } else {
                    SecureField(title, text: $text, prompt: prompt.map(Text.init))
                }
            }

            Button {
                showsPassword.toggle()
            } label: {
                Image(systemName: showsPassword ? "eye.slash" : "eye")
                    .frame(width: 18)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(showsPassword ? "隐藏密码" : "显示密码")
            .help(showsPassword ? "隐藏密码" : "显示密码")
        }
    }
}
