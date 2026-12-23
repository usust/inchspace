import SwiftUI

struct ToolboxCronView: View {
    let model: ToolboxCron
    private let pasteboard: () -> NSPasteboard
    @State private var zoneRequest: ZoneRequest?

    init(model: ToolboxCron, pasteboard: @escaping () -> NSPasteboard = { .general }) {
        self.model = model
        self.pasteboard = pasteboard
    }

    var body: some View {
        let revision = model.revision
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.inlineGap) {
                Text("Cron 表达式").font(.headline)
                Text("分  时  日  月  星期").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                if model.processing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在计算触发时间")
                    Button("取消") { if model.revision == revision { model.cancel() } }
                } else {
                    Button("预览触发时间") {
                        guard ready, model.revision == revision else { return }
                        model.preview()
                    }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.expression.isEmpty || zoneRequest != nil)
                    .help("只在本机计算，不设置或运行任务（⌘Return）")
                    .accessibilityIdentifier("cron.preview")
                }
            }.frame(height: 26)
            ToolboxTextEditor(text: model.expressionBinding, label: "Cron 表达式，分、时、日、月、星期")
                .padding(AppTokens.inlineGap).frame(height: 50).appSurface().id(model.editorID)
            HStack(alignment: .bottom, spacing: AppTokens.inlineGap) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("时区")
                    Button {
                        guard ready, revision == model.revision else { return }
                        zoneRequest = ZoneRequest(revision: revision)
                    } label: {
                        HStack(spacing: 4) {
                            Text(verbatim: zoneLabel).lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.up.chevron.down").font(.caption)
                        }
                    }
                    .help("更换时区，保留当地日期和时间 · \(zoneLabel)")
                    .accessibilityLabel("更换时区，\(zoneLabel)").accessibilityIdentifier("cron.zone")
                    .popover(item: $zoneRequest) { request in
                        CronZonePicker(local: model.local) { zone in
                            guard zoneRequest?.id == request.id else { return }
                            zoneRequest = nil
                            if let zone { model.setZone(zone, revision: request.revision) }
                        }
                    }
                }
                field("基准日期", prompt: "YYYY-MM-DD", binding: model.dayBinding, width: 116)
                field("当地时间", prompt: "HH:mm", binding: model.timeBinding, width: 65)
                Button("现在") { if ready, revision == model.revision { model.useNow() } }
                    .help("使用所选时区的当前日期和时间，精确到分钟").fixedSize()
            }.font(.callout)
            if !model.occurrences.isEmpty { choices(revision: revision) }
            results
            Text("支持 2000–2099 年。跳过不存在的时间，回拨时按实际顺序列出两次。仅预览，不创建或执行任务。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
        .onChange(of: model.revision) { _, _ in zoneRequest = nil }
        .task(id: model.feedback?.id) {
            guard let feedback = model.feedback else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            model.clearFeedback(feedback.id)
        }
        .onDisappear { zoneRequest = nil; model.cancel() }
    }

    private struct ZoneRequest: Identifiable {
        let id = UUID()
        let revision: UUID
    }
    private var zoneLabel: String { model.zone.id == model.local.id ? "本机 · \(model.zone.name)" : model.zone.name }
    private var ready: Bool { (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true }

    private func field(_ title: String, prompt: String, binding: Binding<String>, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextField(title, text: binding, prompt: Text(verbatim: prompt))
                .labelsHidden().monospacedDigit().textFieldStyle(.roundedBorder).autocorrectionDisabled().id(model.editorID)
        }.frame(width: width)
    }

    private func choices(revision: UUID) -> some View {
        HStack(spacing: AppTokens.inlineGap) {
            if let selected = model.selected {
                Text(model.occurrences.first?.id == selected ? "基准取第一次" : "基准取第二次")
            } else {
                Text("请选择回拨次序").foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            ForEach(Array(model.occurrences.enumerated()), id: \.element.id) { index, occurrence in
                Toggle((index == 0 ? "第一次 " : "第二次 ") + occurrence.offset,
                       isOn: Binding(get: { model.selected == occurrence.id }, set: { _ in
                    model.choose(occurrence, revision: revision)
                })).toggleStyle(.button)
            }
        }.font(.callout).monospacedDigit()
    }

    @ViewBuilder private var results: some View {
        if let output = model.output {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                HStack(spacing: AppTokens.inlineGap) {
                    Text("基准之后 · \(output.rows.count) 次").font(.headline).monospacedDigit()
                    Spacer(minLength: 0)
                    if let feedback = model.feedback {
                        Text(feedback.success ? "已复制" : "复制失败").font(.callout).foregroundStyle(.secondary)
                    }
                    Button("复制预览", systemImage: "doc.on.doc") {
                        guard ready, zoneRequest == nil, model.output?.id == output.id else { return }
                        model.copy(output.id, to: pasteboard())
                    }
                    .disabled(output.rows.isEmpty).accessibilityIdentifier("cron.copy")
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                        if let note = output.limitNote { Text(note).foregroundStyle(.secondary) }
                        ForEach(Array(output.rows.enumerated()), id: \.offset) { index, row in
                            HStack(spacing: AppTokens.rowGap) {
                                Text("\(index + 1)").foregroundStyle(.secondary).frame(width: 24, alignment: .trailing)
                                Text(verbatim: row).monospacedDigit().textSelection(.enabled)
                            }.accessibilityElement(children: .combine)
                        }
                    }.padding(AppTokens.rowGap).frame(maxWidth: .infinity, alignment: .leading)
                }.appSurface().id(output.id)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    if let error = model.error {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(AppSeverity.error.color)
                    }
                    Text(verbatim: "单行，最多 256 字节。示例  0 9 * * 1-5  表示每周一至周五 09:00。")
                    Text(verbatim: "每段可单独使用 * 或 */步长，也可用逗号组合数字、范围和范围/步长。星期日可用 0 或 7。")
                    Text(verbatim: "日与星期中有一段以 * 开头时，两段须同时匹配。否则匹配任一段即可。")
                    Text("按所选时区计算基准之后的前 10 次，切换时区保留输入的日期和时间。")
                }.font(.callout).fixedSize(horizontal: false, vertical: true)
                    .padding(AppTokens.rowGap).frame(maxWidth: .infinity, alignment: .leading)
            }.appSurface().id(model.error)
        }
    }
}

private struct CronZonePicker: View {
    let local: ToolboxCron.Zone
    let finish: (ToolboxCron.Zone?) -> Void
    @State private var query = ""
    @State private var selected: String?
    @State private var focusRequest = 0

    var body: some View {
        let places = ToolboxSchedule.Place.matching(query)
        let current = places.first(where: { $0.id == selected }) ?? places.first
        VStack(spacing: AppTokens.inlineGap) {
            HStack {
                LocalToolSearchField(prompt: "城市或 IANA 时区", text: $query, focusRequest: focusRequest, findTitle: "查找时区",
                                     onCancel: escape, onSubmit: { if let current { finish(current.zone) } }, onMove: { step in
                    guard let index = places.firstIndex(where: { $0.id == current?.id }) else { return false }
                    selected = places[min(places.count - 1, max(0, index + step))].id
                    return true
                }, literalInput: true)
                Button("本机") { finish(local) }.help(local.name)
                Button("UTC") { finish(.utc) }
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(places) { place in
                            let active = current?.id == place.id
                            Button { finish(place.zone) } label: {
                                HStack {
                                    Text(verbatim: place.zone.name).font(.callout.monospaced())
                                    Spacer()
                                    Text(verbatim: place.city).foregroundStyle(.secondary)
                                }
                                .padding(7).background(Color.accentColor.opacity(active ? 0.14 : 0), in: .rect(cornerRadius: AppTokens.radiusControl))
                            }.buttonStyle(AppCardButtonStyle()).accessibilityAddTraits(active ? .isSelected : [])
                        }
                    }.padding(3)
                }
                .onChange(of: current?.id) { _, id in if let id { proxy.scrollTo(id) } }
                .overlay { if places.isEmpty { Text("没有匹配的时区").foregroundStyle(.secondary) } }
                .appSurface()
            }
            HStack {
                Text("用 ↑ ↓ 选择，按回车确认。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消", action: { finish(nil) })
            }
        }
        .frame(width: 376, height: 260).padding(AppTokens.rowGap)
        .onChange(of: query) { selected = nil }
        // This picker is read-only. Let a click outside dismiss it while the
        // search field still handles Escape and IME composition locally.
        .onExitCommand(perform: escape)
        .task {
            // The popover may mount before its native search field has a window.
            // Defer one turn so LocalToolSearchField can focus it after attachment.
            await Task.yield()
            focusRequest += 1
        }
    }

    private func escape() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if query.isEmpty { finish(nil) } else { query = "" }
    }
}
