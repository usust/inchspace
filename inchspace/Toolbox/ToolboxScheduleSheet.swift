import SwiftUI

struct ToolboxScheduleSheet: View {
    private typealias Zone = ToolboxSchedule.Zone
    private struct Request: Identifiable {
        let id: UUID
        let source: Bool
    }

    @Environment(\.dismiss) private var dismiss
    @State private var model: ToolboxSchedule
    @State private var request: Request?
    private let pasteboard: () -> NSPasteboard

    init() { self.init(model: ToolboxSchedule(), pasteboard: { .general }) }

    init(model: ToolboxSchedule, pasteboard: @escaping () -> NSPasteboard) {
        _model = State(initialValue: model)
        self.pasteboard = pasteboard
    }

    var body: some View {
        VStack(spacing: 0) {
            if let request {
                ScheduleZonePicker(model: model, choosingSource: request.source) { zone in
                    guard self.request?.id == request.id else { return }
                    self.request = nil
                    guard let zone else { return }
                    if request.source { model.setSource(zone, revision: request.id) }
                    else { model.add(zone, revision: request.id) }
                }.id(request.id)
            } else {
                schedule
            }
        }
        .frame(width: AppTokens.sheetStandard, height: 448)
        .task(id: model.feedback?.id) {
            guard let feedback = model.feedback else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            model.clearFeedback(feedback.id)
        }
        .onDisappear { model.close() }
    }

    private var schedule: some View {
        @Bindable var model = model
        let revision = model.revision
        return VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                AppFeatureTitle("跨时区排期", subtitle: "支持 2000–2099 年，实际时长 1–1440 分钟。更换来源时保留输入的日期和时间。")
                HStack(alignment: .bottom, spacing: AppTokens.rowGap) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("来源时区")
                        Button { openPicker(source: true, revision: revision) } label: {
                            HStack(spacing: 4) {
                                Text(verbatim: zoneName(model.source)).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.up.chevron.down").font(.caption)
                            }
                        }
                        .help("更换来源时区 · \(zoneName(model.source))")
                        .accessibilityLabel("更换来源时区，\(zoneName(model.source))")
                        .accessibilityIdentifier("schedule.source")
                    }
                    input("日期", prompt: "YYYY-MM-DD", text: $model.day, width: 116)
                    input("时间", prompt: "HH:mm", text: $model.time, width: 65)
                    input("时长（分钟）", prompt: "60", text: $model.duration, width: 80)
                }.font(.callout)
                if !model.occurrences.isEmpty {
                    HStack(spacing: AppTokens.inlineGap) {
                        Label("此时刻出现两次", systemImage: "clock.arrow.circlepath").foregroundStyle(.secondary)
                        Spacer(minLength: 0)
                        ForEach(Array(model.occurrences.enumerated()), id: \.element.id) { index, occurrence in
                            let title = (index == 0 ? "第一次 " : "第二次 ") + occurrence.offset
                            Toggle(isOn: Binding(get: { model.selected == occurrence.id }, set: { _ in
                                model.choose(occurrence, revision: revision)
                            })) {
                                HStack(spacing: 4) {
                                    if model.selected == occurrence.id { Image(systemName: "checkmark") }
                                    Text(title)
                                }
                            }.toggleStyle(.button)
                        }
                    }.font(.callout).monospacedDigit()
                }
                HStack {
                    Text("目标时区").font(.headline)
                    Text("\(model.targets.count) / \(ToolboxSchedule.maximumTargets)").foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    Button("添加目标…", systemImage: "plus") { openPicker(source: false, revision: revision) }
                        .disabled(model.targets.count == ToolboxSchedule.maximumTargets)
                        .accessibilityIdentifier("schedule.add")
                }
            }.padding(.horizontal, AppTokens.compactMargin).padding(.top, AppTokens.cardPadding).padding(.bottom, AppTokens.inlineGap)

            ScrollView {
                VStack(spacing: 0) {
                    ForEach([model.source] + model.targets) { zone in
                        if zone.id != model.source.id { Divider() }
                        row(zone, revision: revision)
                    }
                }.padding(.horizontal, AppTokens.rowGap)
            }
            .appSurface().padding(.horizontal, AppTokens.compactMargin)
            HStack(spacing: AppTokens.rowGap) {
                if let issue = model.issue {
                    Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                } else if let feedback = model.feedback {
                    Label(feedback.success ? "已复制排期通知" : "复制失败，请重试", systemImage: feedback.success ? "checkmark.circle" : "exclamationmark.triangle")
                } else {
                    Text("通知包含来源与全部目标时区。").foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button("完成") { model.close(); dismiss() }.keyboardShortcut(.cancelAction)
                Button("复制通知", systemImage: "doc.on.doc") {
                    guard request == nil else { return }
                    model.copy(revision: revision, to: pasteboard())
                }
                .disabled(model.notice == nil).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("schedule.copy")
            }
            .font(.callout).padding(.horizontal, AppTokens.compactMargin).frame(height: 56)
        }
    }

    private func input(_ title: String, prompt: String, text: Binding<String>, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            TextField(title, text: text, prompt: Text(verbatim: prompt))
                .monospacedDigit().textFieldStyle(.roundedBorder).labelsHidden().autocorrectionDisabled()
        }.frame(width: width)
    }

    private func openPicker(source: Bool, revision: UUID) {
        guard revision == model.revision, request == nil else { return }
        model.beginZoneSelection()
        request = Request(id: model.revision, source: source)
    }

    private func zoneName(_ zone: Zone) -> String {
        zone.id == model.local.id ? "本机 · \(zone.name)" : zone.name
    }

    private func row(_ zone: Zone, revision: UUID) -> some View {
        let result = model.windows.first { $0.id == zone.id }
        let source = zone.id == model.source.id
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: AppTokens.inlineGap) {
                Text(source ? "来源" : "目标").font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Text(verbatim: zoneName(zone)).font(.callout.weight(.semibold)).textSelection(.enabled)
                Spacer(minLength: 0)
                if let result, result.changesDay { Text(result.changesYear ? "跨年" : "跨日").font(.caption).foregroundStyle(.secondary) }
                if result?.changesOffset == true { Text("偏移变化").font(.caption).foregroundStyle(.secondary) }
                if !source {
                    Button("移除 \(zone.name)", systemImage: "minus.circle") { model.remove(zone, revision: revision) }
                        .labelStyle(.iconOnly).buttonStyle(.borderless).help("移除 \(zone.name)")
                }
            }
            if let result {
                HStack(spacing: 4) {
                    Text(verbatim: result.start)
                    Spacer(minLength: 2)
                    Image(systemName: "arrow.right").foregroundStyle(.secondary).accessibilityLabel("至")
                    Spacer(minLength: 2)
                    Text(verbatim: result.end)
                }.font(.callout).monospacedDigit().textSelection(.enabled)
            }
        }.padding(.vertical, 10)
    }
}

private struct ScheduleZonePicker: View {
    typealias Zone = ToolboxSchedule.Zone
    let model: ToolboxSchedule
    let choosingSource: Bool
    let finish: (Zone?) -> Void
    @State private var search = ""
    @State private var selected: String?

    var body: some View {
        let places = ToolboxSchedule.Place.matching(search)
        let available = places.filter { reason($0.zone) == nil }
        let active = available.first { $0.id == selected } ?? available.first
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle(choosingSource ? "更换来源时区" : "添加目标时区",
                            subtitle: choosingSource ? "选择已有目标时，原来源会与它交换。" : "可添加 1–5 个目标。来源时区和已添加的时区无需重复选择。")
            HStack {
                LocalToolSearchField(prompt: "搜索城市或 IANA 时区", text: $search, focusRequest: 1, findTitle: "搜索时区",
                                     onCancel: cancel, onSubmit: { if let active { finish(active.zone) } }, onMove: { step in
                    guard let index = available.firstIndex(where: { $0.id == active?.id }) else { return false }
                    selected = available[min(available.count - 1, max(0, index + step))].id
                    return true
                }, literalInput: true)
                Spacer(minLength: 0)
                Button("本机") { finish(model.local) }.disabled(reason(model.local) != nil).help(model.local.name)
                Button("UTC") { finish(.utc) }.disabled(reason(.utc) != nil)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(places) { place in
                            let unavailable = reason(place.zone)
                            let highlighted = place.id == active?.id
                            Button { finish(place.zone) } label: {
                                HStack {
                                    Text(verbatim: place.zone.name).font(.callout.monospaced())
                                    Spacer()
                                    Text(verbatim: place.city).foregroundStyle(.secondary)
                                    if let unavailable { Text(unavailable).font(.caption).foregroundStyle(.secondary) }
                                    else if highlighted { Image(systemName: "checkmark").foregroundStyle(Color.accentColor) }
                                }.padding(9).background(Color.accentColor.opacity(highlighted ? 0.13 : 0), in: .rect(cornerRadius: AppTokens.radiusControl))
                            }
                            .buttonStyle(AppCardButtonStyle()).disabled(unavailable != nil)
                            .accessibilityAddTraits(highlighted ? .isSelected : [])
                        }
                    }.padding(4)
                }
                .onChange(of: active?.id) { _, id in if let id { proxy.scrollTo(id) } }
                .overlay {
                    if places.isEmpty {
                        ContentUnavailableView { Label("没有匹配的时区", systemImage: "magnifyingglass") }
                            actions: { Button("清除搜索") { search = "" } }
                    }
                }.appSurface()
            }
            HStack {
                Text("用 ↑ ↓ 选择，按回车确认。").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("取消") { finish(nil) }.keyboardShortcut(search.isEmpty ? .cancelAction : nil)
            }
        }
        .padding(AppTokens.compactMargin)
        .onExitCommand(perform: cancel)
        .onChange(of: search) { selected = nil }
    }

    private func cancel() {
        if search.isEmpty { finish(nil) } else { search = "" }
    }

    private func reason(_ zone: Zone) -> String? {
        if zone.id == model.source.id { return "当前来源" }
        if !choosingSource && model.targets.contains(where: { $0.id == zone.id }) { return "已添加" }
        return nil
    }
}
