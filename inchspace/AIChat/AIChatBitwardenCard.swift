import SwiftUI

/// Ephemeral instruction for a single local UI. It contains no vault data and isn't Codable.
@MainActor final class BitwardenChatLookup: Identifiable {
    let id = UUID()
    let recordID: UUID?
    let query: String?
    /// Only direct questions are bound to the unlock in effect when the user pressed Send.
    let unlockID: UUID?
    private(set) var started = false

    /// The toolbar key is the only entry point for a free-form local search.
    init() {
        recordID = nil
        query = nil
        unlockID = nil
    }

    init(query: String, recordID: UUID? = nil, unlockID: UUID? = nil) {
        self.recordID = recordID
        self.query = query
        self.unlockID = unlockID
    }

    /// Keep the site for explicit retries. Remounting the card must not replay a search.
    func start() -> Bool {
        guard !started else { return false }
        started = true
        return true
    }

    private static let sitePatterns: [NSRegularExpression] = {
        // These run as the user types. Consume whitespace once across optional prefixes.
        let chinese = #"^\s*+(?:请问?|我想|能不能|可以|能)?+\s*+(?:帮我)?+\s*+"#
            + #"(?:(?:在|用)\s*+(?i:bitwarden)\s*+(?:里|中)?\s*+)?+"#
            + #"(?:查一下|查下|查询|查看|查找|查查|看看|显示|复制|查)?+\s*+(?:我的)?+\s*+"#
        let english = #"(?i)^\s*(?:what(?:['’]s| is) |show |find )?+(?:my |the )?+"#
        let name = #"([\p{L}\p{N}][\p{L}\p{N}._+-]{0,127}?(?: (?i:id))?)"#
        return [
            chinese + name + #"\s*+的?\s*+(?:登录|账号)?密码\s*+(?:是什么|是多少|是啥|吗)?[？?。!！\s]*$"#,
            english + "password for " + name + #"[?\s]*$"#,
            english + name + #" password[?\s]*$"#
        ].compactMap { try? NSRegularExpression(pattern: $0) }
    }()

    private static func siteName(in question: String) -> Substring? {
        guard question.utf8.count <= 512 else { return nil }
        let fullRange = NSRange(question.startIndex..., in: question)
        for expression in sitePatterns {
            if let match = expression.firstMatch(in: question, range: fullRange),
               let range = Range(match.range(at: 1), in: question), question[range].count <= 128 { return question[range] }
        }
        return nil
    }

    /// A direct lookup must match the *whole* user question. Never use a model-supplied
    /// substring here. Free-form requests go through the usual tool confirmation.
    static func directSite(in question: String) -> String? {
        guard let name = siteName(in: question), !question.contains(where: \.isNewline) else { return nil }
        let site = String(name)
        let suffix = question[name.endIndex...]
        let ascii = site.allSatisfy(\.isASCII)
        // A bare phrase such as “随机密码” or “set password” has no lookup intent.
        guard question[..<name.startIndex].contains(where: { !$0.isWhitespace }) || suffix.contains("的") ||
              suffix.contains("是") || (ascii && suffix.contains("密码")) else { return nil }
        if ascii {
            let ambiguous = ["a", "an", "my", "the", "your", "this", "that", "new", "old", "change", "reset", "forgot",
                             "forgotten", "recover", "generate", "create", "strong", "random", "master", "login", "password"]
            return ambiguous.contains(site.lowercased()) ? nil : site
        }
        // Without spaces, an instruction like “不要查GitHub” or “如何重置知乎” can look
        // like a site to the more permissive extractor used for an approval preview.
        guard site.range(of: #"^(?:\p{Han}{2,8}|[a-zA-Z0-9]{1,16}邮箱)$"#, options: .regularExpression) != nil,
              !["登录", "账号", "账户", "网站", "应用", "这个", "那个", "全部", "所有", "随机"].contains(site),
              !["不", "别", "如何", "怎么", "什么是", "修改", "更改", "重置", "重设", "设置", "删除", "生成", "忘记",
                "找回", "解释", "翻译", "假设", "举例", "查", "和", "或", "的"].contains(where: site.contains) else { return nil }
        return site
    }

    static func keyword(suggested: String?, in question: String) -> String? {
        // Prefer the full site in a direct question even if the model shortened it, added
        // a domain suffix or omitted the argument. Never take a site from another turn.
        if let site = siteName(in: question) {
            // A Chinese prefix can run into the name without a space.
            if !site.allSatisfy(\.isASCII), let suggested, let name = site.range(of: suggested, options: .caseInsensitive) {
                return String(site[name])
            }
            return String(site)
        }
        guard let suggested, let match = question.range(of: suggested, options: .caseInsensitive) else { return nil }
        return String(question[match])
    }
}

extension AIChatSession {
    var directBitwardenSite: String? {
        assistantEnabled ? BitwardenChatLookup.directSite(in: info.draft) : nil
    }

    /// A history button can offer a new local search only for the question paired with its reply.
    func bitwardenSite(forReply sequence: Int) -> String? {
        guard let question = messages.last(where: { $0.sequence == sequence - 1 }), question.role == .user else { return nil }
        return BitwardenChatLookup.keyword(suggested: nil, in: question.content)
    }
}

struct AIChatBitwardenCard: View {
    let lookup: BitwardenChatLookup
    let chat: AIChatSession
    @Environment(BitwardenStore.self) private var store
    @FocusState private var searchFocused: Bool
    @State private var hostID = UUID()
    @State private var visibleCount = 3

    private var ready: Bool { store.hostID == hostID && store.phase == .ready && store.activity == nil }
    private var enabled: Bool { lookup.unlockID == nil || chat.assistantEnabled }
    // A lock or expired session should leave the unlock prompt visible, but the
    // original direct request cannot run automatically in a different session.
    private var sameUnlock: Bool { lookup.unlockID == nil || lookup.unlockID == store.unlockID }

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            header
            if store.phase == .ready {
                if lookup.query == nil { search }
                BitwardenFeedback(store: store)
                if store.hostID == hostID, let items = store.results {
                    results(items)
                } else if let query = lookup.query, ready, lookup.started || !sameUnlock {
                    Button("重新查询「\(query)」", systemImage: "arrow.clockwise") { store.search(for: query) }
                        .buttonStyle(.link).accessibilityIdentifier("aiChat.bitwarden.retry")
                }
            } else {
                BitwardenAccountView(store: store, autoFocus: true)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(AppTokens.cardPadding)
        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusPanel))
        .bitwardenHost(store, id: hostID)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aiChat.bitwarden.card")
        .onChange(of: enabled, initial: true) { _, enabled in
            if !enabled, chat.bitwardenLookup === lookup { chat.bitwardenLookup = nil }
        }
        .onChange(of: ready, initial: true) { _, ready in
            guard ready, enabled, sameUnlock, chat.bitwardenLookup === lookup, lookup.start() else { return }
            if let query = lookup.query {
                store.search(for: query)
            } else {
                // Allow the conversation composer to relinquish first responder first.
                Task { @MainActor in
                    await Task.yield()
                    if chat.bitwardenLookup === lookup { searchFocused = true }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: AppTokens.inlineGap) {
            Image(systemName: "lock.shield.fill").font(.title3).foregroundStyle(Color.accentColor)
            Text("Bitwarden").font(.headline)
            Text("仅本机").font(.caption).foregroundStyle(.secondary)
                .padding(.horizontal, 7).padding(.vertical, 3).background(AppTokens.surfaceHover, in: Capsule())
                .help("登录信息仅在本机显示，不会写入聊天记录或发给模型。")
            Spacer(minLength: 0)
            if store.phase == .ready {
                if let query = lookup.query {
                    Button("同步后重查", systemImage: "arrow.triangle.2.circlepath") {
                        store.search(for: query, syncFirst: true)
                    }
                    .disabled(!ready).help("同步 Bitwarden 密码库并重新查询「\(query)」")
                    .accessibilityIdentifier("aiChat.bitwarden.refresh")
                }
                Button("锁定", systemImage: "lock", action: store.lock)
                    .help("锁定密码库并清除当前结果")
                    .accessibilityIdentifier("aiChat.bitwarden.lock")
            }
            Button("收起查询", systemImage: "xmark") { chat.bitwardenLookup = nil }
                .labelStyle(.iconOnly).help("收起查询，保留解锁状态")
                .accessibilityIdentifier("aiChat.bitwarden.close")
        }
        .buttonStyle(.borderless)
    }

    private var search: some View {
        @Bindable var store = store
        return HStack(spacing: AppTokens.inlineGap) {
            TextField("在本机搜索网站、名称或用户名", text: $store.query)
                .textFieldStyle(.roundedBorder).focused($searchFocused)
                .onSubmit(store.search)
                .onChange(of: store.query) { visibleCount = 3 }
                .accessibilityIdentifier("aiChat.bitwarden.search")
            Button("搜索", systemImage: "magnifyingglass", action: store.search)
                .disabled(!store.canSearch)
                .accessibilityIdentifier("aiChat.bitwarden.submit")
            Button("同步密码库", systemImage: "arrow.triangle.2.circlepath", action: store.sync)
                .buttonStyle(.borderless).labelStyle(.iconOnly).help("从 Bitwarden 同步，然后重新搜索")
        }.disabled(store.activity != nil)
    }

    @ViewBuilder private func results(_ items: [BitwardenLogin]) -> some View {
        if items.isEmpty {
            let message = lookup.query.map { "没有找到与「\($0)」匹配的登录项。" } ?? "没有找到匹配的登录项。请换个关键词，或先同步密码库。"
            Label(message, systemImage: "magnifyingglass")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("aiChat.bitwarden.noResults")
        } else {
            if items.count > 1 {
                Text("找到 \(items.count) 个登录项，请核对账号。")
                    .foregroundStyle(.secondary)
            }
            ForEach(items.prefix(visibleCount)) { item in
                login(item)
            }
            if items.count > visibleCount {
                Button("显示更多登录项", systemImage: "chevron.down") { visibleCount += 5 }.buttonStyle(.link)
            }
            Text("显示或复制密码需要验证 Mac 身份。明文显示 15 秒，复制后 30 秒清除。")
                .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func login(_ item: BitwardenLogin) -> some View {
        let value = store.selected == item ? store.revealed : nil
        return VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.inlineGap) {
                Text(verbatim: item.name.isEmpty ? "未命名登录项" : item.name).font(.headline).lineLimit(2)
                if let host = item.host { Text(verbatim: host).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
                Spacer(minLength: 0)
                if let site = item.website {
                    Link(destination: site) { Label("打开网站", systemImage: "arrow.up.right.square") }
                        .fixedSize().help(site.absoluteString)
                }
            }
            Divider()
            HStack(spacing: AppTokens.rowGap) {
                Text("账号").foregroundStyle(.secondary)
                Text(verbatim: item.username.isEmpty ? "未填写" : item.username)
                    .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                if !item.username.isEmpty {
                    Button("复制账号", systemImage: "doc.on.doc") { store.copyUsername(for: item) }
                        .buttonStyle(.borderless).accessibilityIdentifier("aiChat.bitwarden.copyUsername")
                }
            }
            if item.restricted {
                Label(BitwardenError.restricted.localizedDescription, systemImage: "lock.fill")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: AppTokens.rowGap) {
                    Text("密码").foregroundStyle(.secondary)
                    Text(verbatim: value ?? "••••••••••••")
                        .font(.body.monospaced()).textSelection(.disabled)
                        .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(value == nil ? "密码已隐藏" : "密码已显示")
                    Button(value == nil ? "显示" : "隐藏", systemImage: value == nil ? "eye" : "eye.slash") {
                        if value != nil { store.hide() }
                        else { store.select(item.id); store.access(.reveal) }
                    }
                    .buttonStyle(.borderless).accessibilityIdentifier("aiChat.bitwarden.reveal")
                    Button("复制密码", systemImage: "doc.on.doc") {
                        store.select(item.id)
                        store.access(.copy)
                    }
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("aiChat.bitwarden.copyPassword")
                }
            }
        }
        .disabled(store.activity != nil)
        .padding(AppTokens.rowGap)
        .background(AppTokens.surfaceCard, in: .rect(cornerRadius: AppTokens.radiusCard))
    }
}
