import Foundation
import SwiftUI

/// The user reviews a specific set of destinations. A new gateway invalidates
/// the one-off review even when the stored settings have not changed.
struct NetworkProbeReview: Equatable {
    let settings: NetworkHealthSettings
    let gateway: String?

    init(settings: NetworkHealthSettings, gateway: String?) {
        self.settings = settings
        self.gateway = settings.enabledTargets.contains { $0.method == .gateway } ? gateway : nil
    }

    func address(_ target: NetworkTarget) -> String {
        if target.method != .gateway { return target.address }
        return gateway.map { "当前网关 \($0)" } ?? "当前未确定网关，本次跳过"
    }
}

struct NetworkProbeConfirmation: View {
    enum Mode { case once, automatic, changes }
    let review: NetworkProbeReview
    let mode: Mode
    let confirm: () -> Void
    let cancel: () -> Void

    private var action: String {
        switch mode {
        case .once: "仅检测一次"
        case .automatic: "开启自动监测"
        case .changes: review.settings.enabledTargets.isEmpty ? "保存并停止监测" : "保存并继续监测"
        }
    }

    var body: some View {
        let targets = review.settings.enabledTargets
        let frequency = mode == .once || targets.isEmpty ? "" : " · 每 \(review.settings.interval) 秒检测一次"
        AppEditorSheet("核对检测目标", subtitle: "\(targets.count) 个启用的目标\(frequency)", tool: .networkHealth) {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    if targets.isEmpty {
                        Text("没有启用的检测目标。保存后会停止自动监测。")
                    } else {
                        if mode == .once {
                            Text("只检测一轮，不开启自动监测或桌宠提醒。")
                        } else {
                            Text("收起窗口后继续监测。异常目标会每隔 5 秒复核，最多加测两次。")
                        }
                        ForEach(targets) { target in
                            VStack(alignment: .leading, spacing: 4) {
                                Text("\(review.settings.name(for: target.group)) · \(target.name)").font(.headline)
                                Text(verbatim: review.address(target)).font(.callout.monospaced())
                                    .textSelection(.enabled).privacySensitive()
                                Text("\(target.method.title) · 超时 \(target.timeout) 秒 · 延迟阈值 \(target.threshold) ms")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Divider()
                        }
                        if targets.contains(where: { $0.method == .https }) {
                            Text("HTTPS 只发 HEAD 请求并读取响应头，2xx 为成功。不跟随重定向，不发送 Cookie 或登录凭据。")
                        }
                        if targets.contains(where: { $0.method != .https }) {
                            Text("每个内网 IP 或网关每轮发送一次 Ping。切换网络后，默认网关随系统更新。")
                        }
                    }
                }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, AppTokens.compactMargin)
                .padding(.bottom, AppTokens.cardPadding)
            }.frame(minHeight: 160, idealHeight: 340, maxHeight: 380)
        } footer: {
            Button("取消", role: .cancel, action: cancel).keyboardShortcut(.cancelAction)
            Button(action, action: confirm).buttonStyle(.borderedProminent)
                .disabled(mode != .changes && targets.isEmpty)
        }
    }
}

extension NetworkHealthSettings {
    func newTarget(in group: NetworkGroup) -> NetworkTarget {
        let method: NetworkMethod = group == .lan && !targets.contains(where: { $0.method == .gateway }) ? .gateway : .https
        return NetworkTarget(group: group, method: method, threshold: NetworkTarget.defaultThreshold(for: group, method: method))
    }

    func updating(_ target: NetworkTarget) -> Self {
        var result = self
        if let index = result.targets.firstIndex(where: { $0.id == target.id }) { result.targets[index] = target }
        else { result.targets.append(target) }
        return result
    }

    mutating func move(_ id: UUID, by offset: Int) {
        guard let index = targets.firstIndex(where: { $0.id == id }), targets.indices.contains(index + offset) else { return }
        targets.swapAt(index, index + offset)
    }
}

struct NetworkHealthEditor: View {
    @ObservedObject var store: NetworkHealthStore
    @Environment(\.dismiss) private var dismiss
    @State private var draft: NetworkHealthSettings
    @State private var editing: NetworkTarget?
    @State private var reviewing = false
    @State private var restore = false
    private let direct: Bool
    let onSave: (NetworkHealthSettings) -> Void

    init(store: NetworkHealthStore, initialTarget: NetworkTarget?, onSave: @escaping (NetworkHealthSettings) -> Void) {
        self.store = store
        direct = initialTarget != nil
        _draft = State(initialValue: store.settings)
        _editing = State(initialValue: initialTarget)
        self.onSave = onSave
    }

    /// A target is kept outside the parent draft until the user accepts it.
    private var proposal: NetworkHealthSettings { editing.map { draft.updating($0) } ?? draft }
    private var targetExists: Bool { draft.targets.contains { $0.id == editing?.id } }
    private var title: String {
        if editing == nil { return "检测设置" }
        return targetExists ? "编辑检测目标" : "添加检测目标"
    }
    private var validationError: String? {
        if let editing, !direct { return editing.validationError }
        return proposal.validationError
    }

    var body: some View {
        AppEditorSheet(title, width: AppTokens.sheetStandard, tool: .networkHealth) {
            Form {
                if let target = Binding($editing) {
                    NetworkTargetFields(target: target, settings: draft, gateway: store.path?.gateway)
                } else {
                    preferences
                }
            }
            .formStyle(.grouped).frame(minHeight: 260, idealHeight: 370, maxHeight: 430)
            if let error = validationError {
                Label(error, systemImage: "info.circle").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, AppTokens.cardPadding)
                    .padding(.vertical, AppTokens.inlineGap)
            }
        } footer: {
            if editing == nil {
                Button("恢复默认…") { restore = true }
                Spacer()
            }
            Button("取消", role: .cancel) {
                if editing != nil && !direct { editing = nil } else { dismiss() }
            }.keyboardShortcut(.cancelAction)
            Button(editing != nil && !direct ? "完成" : store.automatic ? "核对并保存…" : "保存", action: commit)
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(validationError != nil)
        }
        .sheet(isPresented: $reviewing) {
            NetworkProbeConfirmation(review: .init(settings: proposal, gateway: store.path?.gateway), mode: .changes) {
                reviewing = false
                onSave(proposal)
            } cancel: { reviewing = false }
        }
        .alert("恢复默认目标和检测间隔？", isPresented: $restore) {
            Button("取消", role: .cancel) {}
            Button("恢复默认", role: .destructive) { draft = .initial }
        } message: { Text("保存后会替换自定义分组和目标。") }
    }

    private func commit() {
        guard validationError == nil else { return }
        if editing != nil && !direct {
            draft = proposal
            editing = nil
        } else if store.automatic { reviewing = true }
        else { onSave(proposal) }
    }

    @ViewBuilder private var preferences: some View {
        Section("自动监测") {
            NetworkNumberField(title: "检测间隔", unit: "秒", range: 10...3600, value: $draft.interval)
        }
        Section("检测分组") {
            ForEach(NetworkGroup.allCases) { group in
                let fields = Binding(get: { draft.groups[group] ?? .init(name: group.title) }, set: { draft.groups[group] = $0 })
                HStack {
                    Toggle("启用\(group.title)", isOn: fields.enabled).toggleStyle(.checkbox)
                    TextField("\(group.title)名称", text: fields.name).labelsHidden().textFieldStyle(.roundedBorder)
                }
            }
        }
        Section("检测目标 · 每组首个启用的目标用于概览") {
            ForEach($draft.targets) { $target in
                HStack(spacing: AppTokens.inlineGap) {
                    Toggle("启用\(target.name)", isOn: $target.enabled).labelsHidden().toggleStyle(.checkbox)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(draft.name(for: target.group)) · \(target.name)").lineLimit(1)
                        Text(verbatim: target.destination).font(.caption).lineLimit(1).truncationMode(.middle)
                            .foregroundStyle(.secondary).help(target.destination)
                    }
                    Spacer(minLength: 4)
                    Button("上移 \(target.name)", systemImage: "chevron.up") { draft.move(target.id, by: -1) }
                        .disabled(draft.targets.first?.id == target.id).help("上移")
                    Button("下移 \(target.name)", systemImage: "chevron.down") { draft.move(target.id, by: 1) }
                        .disabled(draft.targets.last?.id == target.id).help("下移")
                    Button("编辑 \(target.name)", systemImage: "pencil") { editing = target }.help("编辑")
                    Button("删除 \(target.name)", systemImage: "trash", role: .destructive) {
                        let id = target.id
                        draft.targets.removeAll { $0.id == id }
                    }.help("从草稿移除，保存后生效")
                }.labelStyle(.iconOnly).buttonStyle(.borderless)
            }
            Button("添加目标…", systemImage: "plus") { editing = draft.newTarget(in: .lan) }
                .disabled(draft.targets.count >= 24)
        }
    }
}

private struct NetworkTargetFields: View {
    @Binding var target: NetworkTarget
    let settings: NetworkHealthSettings
    let gateway: String?

    var body: some View {
        Section("目标") {
            TextField("名称", text: $target.name, prompt: Text("例如公司服务"))
            Picker("分组", selection: Binding(get: { target.group }, set: { group in
                configure(group, method: group == .lan ? target.method : .https)
            })) {
                ForEach(NetworkGroup.allCases) { Text(settings.name(for: $0)).tag($0) }
            }
            Picker("检测方式", selection: Binding(get: { target.method }, set: { configure(target.group, method: $0) })) {
                ForEach(target.group == .lan ? NetworkMethod.allCases : [.https]) { Text($0.title).tag($0) }
            }
            switch target.method {
            case .gateway:
                LabeledContent("当前网关", value: gateway ?? "暂时无法确定")
            case .https:
                TextField("HTTPS 地址", text: $target.address, prompt: Text("https://example.com/health"))
                Text("选择支持 HEAD 的 HTTPS 服务。请勿在地址中包含密钥。")
                    .font(.caption).foregroundStyle(.secondary)
            case .ping:
                TextField("局域网 IP", text: $target.address, prompt: Text("192.168.1.1"))
            }
        }
        Section("判断条件") {
            NetworkNumberField(title: "超时时间", unit: "秒", range: 1...30, value: $target.timeout)
            NetworkNumberField(title: "高延迟阈值", unit: "ms", range: 1...30000, value: $target.threshold)
        }
        Section {
            Toggle("启用此目标", isOn: $target.enabled)
            Toggle("参与桌宠网络提醒", isOn: $target.alerts)
            if !settings.isEnabled(target.group) {
                Text("此分组已停用。请在检测设置中启用分组。")
            }
        }
    }

    private func configure(_ group: NetworkGroup, method: NetworkMethod) {
        if target.threshold == NetworkTarget.defaultThreshold(for: target.group, method: target.method) {
            target.threshold = NetworkTarget.defaultThreshold(for: group, method: method)
        }
        if target.method != method { target.address = "" }
        target.group = group
        target.method = method
    }
}

private struct NetworkNumberField: View {
    let title: String
    let unit: String
    let range: ClosedRange<Int>
    @Binding var value: Int

    var body: some View {
        LabeledContent(title) {
            TextField(title, text: Binding(get: { value == 0 ? "" : String(value) }, set: { value = Int($0) ?? 0 }),
                      prompt: Text("\(range.lowerBound)–\(range.upperBound)"))
                .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit().frame(width: 90)
            Text(unit)
            Stepper(title, value: $value, in: range).labelsHidden()
        }
    }
}
