import SwiftUI

struct DeveloperToolboxView: WorkspacePage {
    @Bindable var model: DeveloperToolbox
    @State private var copied: CopyTarget?
    @State private var copyRequest = 0
    @State private var sheet: Sheet?
    private enum Sheet: Identifiable {
        case schedule, timeIntervals, urlQuery
        var id: Self { self }
    }
    private enum CopyTarget: Equatable { case result, timestamp, date, lists, color(ToolboxColors.Side, ToolboxColors.Format) }

    var pageContent: some View {
        VStack(spacing: 16) {
            ViewThatFits(in: .horizontal) {
                modePicker(compact: false).pickerStyle(.segmented).labelsHidden().fixedSize()
                HStack(spacing: AppTokens.rowGap) {
                    modePicker(compact: true).pickerStyle(.menu).fixedSize()
                    Text("共 \(DeveloperToolbox.Mode.allCases.count) 项").font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
            }
            if let message = model.error { AppBanner(message, severity: .error) }
            if let status = model.status { AppBanner(status, severity: .success) }
            switch model.mode {
            case .json, .url, .table, .jsonLines: textTools
            case .time: time
            case .cron: ToolboxCronView(model: model.cron)
            case .comparison: ToolboxComparisonView(model: model.comparison)
            case .lists: ToolboxListsView(model: model.lists, copied: copied == .lists) { copy($0, .lists) }
            case .inspection: inspectionTools
            case .colors:
                ToolboxColorsView(model: model.colors, copied: { copied == .color($0, $1) }) { value, side, format in
                    copy(value, .color(side, format))
                }
                .onChange(of: model.colors.foreground) { resetColorFeedback() }
                .onChange(of: model.colors.background) { resetColorFeedback() }
                .onChange(of: model.colors.editorID) { resetColorFeedback() }
            }
        }.padding(20).frame(maxWidth: AppTokens.browserWidth, maxHeight: .infinity, alignment: .top)
        .appWindowToolbar(.toolbox, subtitle: "只在本机处理 · 输入不会保存到磁盘") {
            Button("清空", systemImage: "trash") {
                switch model.mode {
                case .json, .url, .table, .inspection, .jsonLines: model.clearInput()
                case .time: model.clearTime()
                case .comparison: model.comparison.clear()
                case .lists: model.lists.clear()
                case .colors: model.colors.clear()
                case .cron: model.cron.clear()
                }
            }.disabled(sheet != nil).help("清空当前工具的输入和结果")
        }
        .preference(key: WorkspaceEditorPresented.self, value: sheet != nil)
        .sheet(item: $sheet) { item in
            switch item {
            case .schedule: ToolboxScheduleSheet()
            case .timeIntervals: ToolboxTimeIntervalsView()
            case .urlQuery: ToolboxURLQuerySheet()
            }
        }
        .onChange(of: model.mode) { copied = nil; sheet = nil }
        .onChange(of: model.result) { copied = nil }
        .onChange(of: model.lists.operation) { copied = nil }
        .onChange(of: model.lists.editorID) {
            guard model.mode == .lists else { return }
            copied = nil
            model.error = nil
        }
        .onChange(of: model.timestampToCopy) { copied = nil }
        .onChange(of: model.utc) { copied = nil }
        .task(id: copyRequest) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }

    private func modePicker(compact: Bool) -> some View {
        Picker("切换工具", selection: $model.mode) {
            ForEach(DeveloperToolbox.Mode.allCases) { mode in
                Text(compact ? mode.navigationTitle : mode.rawValue).tag(mode)
            }
        }
        .accessibilityIdentifier("toolbox.mode")
        .accessibilityHint("共 \(DeveloperToolbox.Mode.allCases.count) 项，切换时保留各工具的草稿")
    }

    private var textTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.mode == .table {
                tableOptions
            } else if model.mode == .url {
                HStack(spacing: AppTokens.inlineGap) {
                    Text(verbatim: "按 URL 组件编码，空格转换为 %20")
                        .font(.callout).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("核对网址参数…", systemImage: "list.bullet.rectangle") { sheet = .urlQuery }
                        .buttonStyle(.bordered).fixedSize()
                        .help("在独立窗口查看或对比网址的查询参数，保留当前输入和结果")
                        .accessibilityIdentifier("urlQuery.open")
                }
            } else if model.mode == .jsonLines {
                Text(model.jsonLinesDirection == .toArray
                     ? "每行一个 JSON 值，忽略空行和仅含空格或 Tab 的行。最多 10 万条。"
                     : "输入 JSON 数组，每个顶层元素输出一行。最多 10 万条。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                if model.mode == .table {
                    Text(model.firstRowAsKeys ? "首行作为字段名，每行转为一个对象。所有值保留为字符串。" : "保留首行，每行转为一个字符串数组。")
                        .font(.callout).foregroundStyle(.secondary)
                } else if model.mode == .jsonLines {
                    Picker("转换方向", selection: $model.jsonLinesDirection) {
                        ForEach(ToolboxJSONLines.Direction.allCases, id: \.self) { direction in
                            Text(direction.rawValue).tag(direction)
                        }
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                } else { pasteButton }
                Spacer()
                if model.processing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在处理文本")
                    Button("取消", action: model.cancelConversion).keyboardShortcut(.cancelAction)
                } else if model.mode == .table {
                    Button("转为 JSON") { model.convertTable() }
                        .buttonStyle(.borderedProminent).disabled(model.input.isEmpty)
                        .keyboardShortcut(.return, modifiers: .command).help("按当前分隔符转换（⌘Return）")
                } else if model.mode == .jsonLines {
                    Button("开始转换") { model.convertJSONLines() }
                        .buttonStyle(.borderedProminent).disabled(model.input.isEmpty)
                        .keyboardShortcut(.return, modifiers: .command).help("按所选方向转换（⌘Return）")
                } else if model.mode == .json {
                    Group {
                        Button("校验") { model.run(.validate) }
                        Button("压缩") { model.run(.minify) }
                        Button("格式化") { model.run(.format) }
                            .buttonStyle(.borderedProminent)
                    }.disabled(model.input.isEmpty)
                } else {
                    Group {
                        Button("解码") { model.run(.decode) }
                        Button("编码") { model.run(.encode) }
                            .buttonStyle(.borderedProminent)
                    }.disabled(model.input.isEmpty)
                }
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading) {
                    HStack {
                        Text("输入").font(.headline)
                        if model.mode == .table || model.mode == .jsonLines { Spacer(); pasteButton }
                    }.frame(height: 26)
                    ToolboxTextEditor(text: model.editorBinding, label: "输入")
                        .id(model.editorID).padding(10).appSurface()
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text(model.mode == .table ? "JSON" : "结果").font(.headline)
                        if let size = model.tableSize {
                            Text("\(size.rows) 行 · \(size.columns) 列").monospacedDigit()
                                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                                .accessibilityLabel("\(size.rows) 行数据，\(size.columns) 列")
                        }
                        Spacer()
                        Button(copied == .result ? "已复制" : "复制结果") { copy(model.result, .result) }
                            .disabled(model.result.isEmpty).fixedSize()
                    }.frame(height: 26)
                    if model.tableSize?.columns == 1 {
                        Label("只识别到一列，请检查分隔符。", systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    if let size = model.jsonLinesSize {
                        Text(model.jsonLinesDirection == .toArray
                             ? "数组含 \(size.count) 条记录 · 已忽略 \(size.skipped) 个空白行"
                             : size.count == 0 ? "空数组，已转换为 0 条记录。" : "逐行 JSON · \(size.count) 条记录")
                            .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    }
                    let preview = DeveloperToolbox.preview(model.result)
                    if preview.truncated {
                        Text("仅显示部分内容，复制可获取完整结果。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        Text(verbatim: preview.text)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
                }
            }
        }
    }

    private var inspectionTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                pasteButton
                Text("仅分析当前草稿的 UTF-8 表示，不读取文件或写入磁盘。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                if model.processing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在分析文本")
                    Button("取消", action: model.cancelConversion).keyboardShortcut(.cancelAction)
                } else {
                    Button("开始分析", action: { _ = model.inspectText() })
                        .buttonStyle(.borderedProminent).disabled(model.inspection.isEmpty)
                        .keyboardShortcut(.return, modifiers: .command)
                }
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading) {
                    Text("输入").font(.headline).frame(height: 26)
                    ToolboxTextEditor(text: model.editorBinding, label: "文本检查输入")
                        .id(model.editorID).padding(10).appSurface()
                }
                VStack(alignment: .leading) {
                    Text("检查结果").font(.headline).frame(height: 26)
                    ScrollView {
                        if let output = model.inspectionResult {
                            inspectionOutput(output)
                        } else {
                            Text("输入文本后点击“开始分析”。结果仅保留在本机内存中。")
                                .font(.callout).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
                }
            }
        }
    }

    private func inspectionOutput(_ output: ToolboxTextInspection.Output) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Text("示例中的 ⟦…⟧ 标记命中位置，\\u{...} 表示不可见或控制字符。类别统计可重叠。")
                .font(.caption).foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 110), alignment: .leading)], alignment: .leading,
                      spacing: AppTokens.inlineGap) {
                inspectionMetric("UTF-8 字节数", output.byteCount)
                inspectionMetric("物理行数", output.lineCount)
                inspectionMetric("Tab 总次数", output.tabCount)
                inspectionMetric("零宽空格总次数", output.zeroWidthSpaceCount)
                inspectionMetric("开头 BOM 次数", output.bomCount)
                inspectionMetric("内部 U+FEFF 次数", output.internalFEFFCount)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text("换行").font(.subheadline.weight(.medium))
                Text("LF \(output.lfCount) 次 · CRLF \(output.crlfCount) 次 · CR \(output.crCount) 次" +
                     (output.mixedLineEndings ? " · 混合" : ""))
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                Text("含行末空格 \(output.trailingSpaceCount) 行 · 含行末 Tab \(output.trailingTabCount) 行")
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            }
            ForEach(ToolboxTextInspection.Category.allCases, id: \.self) { category in
                let count = output.count(for: category)
                let samples = output.examples(for: category)
                if count > 0 {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(category.title).font(.subheadline.weight(.medium))
                            Text("\(count) \(category == .trailingSpace || category == .trailingTab ? "行" : "次")")
                                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                            Spacer()
                            if samples.count < count {
                                Text("示例 \(samples.count)/\(count)").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        ForEach(samples, id: \.bytePosition) { sample in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("第 \(sample.line) 行 · UTF-8 第 \(sample.bytePosition) 字节")
                                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                                Text(verbatim: sample.snippet)
                                    .font(.system(.callout, design: .monospaced))
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func inspectionMetric(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text("\(value)").font(.headline).monospacedDigit()
        }
    }

    private var pasteButton: some View {
        Button("粘贴", systemImage: "doc.on.clipboard") {
            model.paste(ToolboxClipboard.text(from: NSPasteboard.general))
        }.disabled(model.processing).help("用剪贴板文本替换输入")
    }

    private var tableOptions: some View {
        HStack(spacing: AppTokens.cardPadding) {
            Picker("分隔符", selection: $model.tableFormat) {
                ForEach(ToolboxDelimitedText.Format.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.fixedSize()
            Toggle("首行作为字段名", isOn: $model.firstRowAsKeys)
                .help("字段名不能为空或重复。取消勾选可把首行也作为数据。")
        }
    }

    private var time: some View {
        Form {
            Section {
                Picker("单位", selection: $model.milliseconds) {
                    Text("秒").tag(false)
                    Text("毫秒").tag(true)
                }.pickerStyle(.segmented).frame(maxWidth: 250)
                HStack {
                    TextField("Unix 时间戳", text: $model.timestamp, prompt: Text(model.milliseconds ? "整数毫秒" : "秒，可含三位小数"))
                        .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                        .onSubmit(model.convertTime)
                    Button("转为日期", action: model.convertTime).buttonStyle(.borderedProminent).fixedSize()
                        .disabled(model.timestamp.isEmpty || model.date != nil)
                    Button(copied == .timestamp ? "已复制" : "复制时间戳") {
                        if let value = model.timestampToCopy { copy(value, .timestamp) }
                    }.fixedSize().disabled(model.timestampToCopy == nil)
                }
            } header: {
                ViewThatFits(in: .horizontal) {
                    timeHeader
                    timeHeader.labelStyle(.titleOnly)
                }
            }
            Section("ISO 8601 日期与时间") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        TextField("ISO 8601 日期与时间", text: $model.isoTime, prompt: Text(verbatim: "2024-02-29T12:34:56.789Z"))
                            .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
                            .onSubmit(model.convertISOTime)
                        Button("转为时间戳", action: model.convertISOTime).buttonStyle(.borderedProminent).fixedSize()
                            .disabled(model.date != nil || model.isoTime.isEmpty)
                        Button(copied == .date ? "已复制" : "复制日期") {
                            if let current = model.isoDate(in: model.timeZone) { copy(current, .date) }
                        }.fixedSize().disabled(model.date == nil)
                    }
                    if model.hasBothTimeDrafts {
                        Label("两栏均已编辑，转换成功后会替换另一栏的草稿。", systemImage: "info.circle")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("请带上 Z 或时区偏移（如 +08:00），小数秒最多 3 位。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                Picker("显示时区", selection: $model.utc) {
                    Text("本机 · \(TimeZone.current.identifier)").tag(false)
                    Text("UTC").tag(true)
                }
                if model.displayZone != model.timeZone {
                    Text("超出本机时区的可显示范围，已用 UTC 显示。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                HStack {
                    if let date = model.pickerDate {
                        Text("日期与时间")
                        Spacer()
                        SecondDatePicker(date: date, zone: model.displayZone, edit: model.editDate).fixedSize()
                    } else {
                        Text(model.date == nil ? "请先转换任意一栏，或点按“现在”。" : "1582 年 10 月 15 日前的日期请直接编辑 ISO 8601。")
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    Button("现在") { model.useDate(.now) }
                }
            }
        }.formStyle(.grouped)
    }

    private var timeHeader: some View {
        HStack {
            Text("Unix 时间戳").fixedSize()
            Spacer(minLength: 0)
            Button("时间间隔核对…", systemImage: "clock.arrow.2.circlepath") {
                guard model.mode == .time, sheet == nil else { return }
                sheet = .timeIntervals
            }
            .buttonStyle(.bordered).fixedSize()
            .help("按输入顺序核对多个时间点之间的间隔、重复和倒序，保留当前时间戳和日期草稿")
            .accessibilityIdentifier("timeIntervals.open")
            Button("跨时区排期…", systemImage: "globe.asia.australia") {
                guard model.mode == .time, sheet == nil else { return }
                sheet = .schedule
            }
            .buttonStyle(.bordered).fixedSize()
            .help("查看多个时区的起止时间并复制通知，保留当前时间戳和日期草稿")
            .accessibilityIdentifier("schedule.open")
        }
    }

    private func resetColorFeedback() {
        guard model.mode == .colors else { return }
        copied = nil
        model.error = nil
    }

    private func copy(_ value: String, _ target: CopyTarget) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(value, forType: .string) ? target : nil
        copyRequest += 1
        let failure = "写入剪贴板失败，请重试。"
        if copied == nil { model.status = nil; model.error = failure }
        else if model.error == failure { model.error = nil }
    }
}

/// SwiftUI's macOS DatePicker only edits hours and minutes.
private struct SecondDatePicker: NSViewRepresentable {
    let date: Date
    let zone: TimeZone
    let edit: (Date) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(edit: edit) }

    func makeNSView(context: Context) -> NSDatePicker {
        let picker = NSDatePicker()
        picker.datePickerStyle = .textFieldAndStepper
        picker.datePickerElements = [.yearMonthDay, .hourMinuteSecond]
        picker.cell?.isEditable = true
        picker.isContinuous = true
        picker.target = context.coordinator
        picker.action = #selector(Coordinator.changed(_:))
        picker.setAccessibilityLabel("日期与时间，精确到秒")
        return picker
    }

    func updateNSView(_ picker: NSDatePicker, context: Context) {
        if picker.timeZone != zone || picker.calendar?.identifier != .iso8601 {
            var calendar = Calendar(identifier: .iso8601)
            calendar.timeZone = zone
            picker.calendar = calendar
            picker.timeZone = zone
        }
        if picker.dateValue != date { picker.dateValue = date }
    }

    final class Coordinator {
        let edit: (Date) -> Void
        init(edit: @escaping (Date) -> Void) { self.edit = edit }

        @objc func changed(_ picker: NSDatePicker) { edit(picker.dateValue) }
    }
}
