import SwiftUI

struct DeveloperToolboxView: WorkspacePage {
    @Bindable var model: DeveloperToolbox
    @State private var copied: CopyTarget?
    @State private var copyRequest = 0
    private enum CopyTarget { case result, timestamp, date }

    var pageContent: some View {
        VStack(spacing: 16) {
            Picker("工具", selection: $model.mode) {
                ForEach(DeveloperToolbox.Mode.allCases) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(maxWidth: 390)
            if let message = model.error { AppBanner(message, severity: .error) }
            if let status = model.status { AppBanner(status, severity: .success) }
            if model.mode == .time { time } else { textTools }
        }.padding(20).frame(maxWidth: AppTokens.browserWidth, maxHeight: .infinity, alignment: .top)
        .appWindowToolbar(.toolbox, subtitle: "只在本机处理 · 输入不会保存到磁盘") {
            Button("清空", systemImage: "trash") {
                if model.mode == .time { model.clearTime() }
                else { model.input = "" }
            }.help("清空当前工具的输入和结果")
        }
        .onChange(of: model.mode) { copied = nil }
        .onChange(of: model.result) { copied = nil }
        .onChange(of: model.timestampToCopy) { copied = nil }
        .onChange(of: model.utc) { copied = nil }
        .task(id: copyRequest) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copied = nil
        }
    }

    private var textTools: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button("粘贴", systemImage: "doc.on.clipboard") {
                    model.paste(NSPasteboard.general.string(forType: .string))
                }.disabled(model.processing)
                Spacer()
                if model.processing {
                    ProgressView().controlSize(.small).accessibilityLabel("正在处理文本")
                    Button("取消", action: model.cancelConversion).keyboardShortcut(.cancelAction)
                } else if model.mode == .json {
                    Group {
                        Button("校验") { model.run(.validate) }
                        Button("压缩") { model.run(.minify) }
                        Button("格式化") { model.run(.format) }
                            .buttonStyle(.borderedProminent)
                    }.disabled(model.input.isEmpty)
                } else {
                    Text(verbatim: "按 URL 组件编码，空格转换为 %20").font(.callout).foregroundStyle(.secondary)
                    Group {
                        Button("解码") { model.run(.decode) }
                        Button("编码") { model.run(.encode) }
                            .buttonStyle(.borderedProminent)
                    }.disabled(model.input.isEmpty)
                }
            }
            HStack(spacing: 16) {
                VStack(alignment: .leading) {
                    Text("输入").font(.headline).frame(height: 26)
                    TextEditor(text: model.editorBinding).id(model.editorID).scrollContentBackground(.hidden)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced)).padding(10).appSurface().accessibilityLabel("输入")
                }
                VStack(alignment: .leading) {
                    HStack {
                        Text("结果").font(.headline)
                        Spacer()
                        Button(copied == .result ? "已复制" : "复制结果") { copy(model.result, .result) }.disabled(model.result.isEmpty)
                    }.frame(height: 26)
                    let longResult = model.result.utf8.count > 65_536
                    if longResult {
                        Text("仅预览前 16,384 个字符，复制可获取完整结果。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ScrollView {
                        Text(verbatim: longResult ? String(model.result.prefix(16_384)) : model.result)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding(12)
                    }.frame(maxWidth: .infinity, maxHeight: .infinity).appSurface()
                }
            }
        }
    }

    private var time: some View {
        let zone = model.utc ? TimeZone.gmt : TimeZone.current
        return Form {
            Section("Unix 时间戳") {
                Picker("单位", selection: $model.milliseconds) {
                    Text("秒").tag(false)
                    Text("毫秒").tag(true)
                }.pickerStyle(.segmented).frame(maxWidth: 250)
                HStack {
                    TextField(model.milliseconds ? "整数毫秒" : "秒，可含三位小数", text: $model.timestamp)
                        .textFieldStyle(.roundedBorder).monospacedDigit().onSubmit(model.convertTime)
                    Button("转为日期", action: model.convertTime).buttonStyle(.borderedProminent).disabled(model.timestamp.isEmpty)
                    Button(copied == .timestamp ? "已复制" : "复制时间戳") {
                        if let value = model.timestampToCopy { copy(value, .timestamp) }
                    }.disabled(model.timestampToCopy == nil)
                }
            }
            Section("日期与时间") {
                Picker("时区", selection: $model.utc) {
                    Text("本机 · \(TimeZone.current.identifier)").tag(false)
                    Text("UTC").tag(true)
                }
                HStack {
                    if let date = model.pickerDate {
                        Text("日期与时间")
                        Spacer()
                        SecondDatePicker(date: date, zone: zone, edit: model.editDate).fixedSize()
                    } else {
                        Text("请先转换时间戳，或点按“现在”开始编辑日期。").foregroundStyle(.secondary)
                        Spacer()
                    }
                    Button("现在") { model.useDate(.now) }
                }
                if let iso = model.isoDate(in: zone) {
                    HStack {
                        Text("ISO 8601").foregroundStyle(.secondary)
                        Spacer()
                        Text(verbatim: iso).monospacedDigit().textSelection(.enabled)
                        Button(copied == .date ? "已复制" : "复制日期") {
                            if let current = model.isoDate(in: zone) { copy(current, .date) }
                        }
                    }
                }
            }
        }.formStyle(.grouped)
    }

    private func copy(_ value: String, _ target: CopyTarget) {
        NSPasteboard.general.clearContents()
        copied = NSPasteboard.general.setString(value, forType: .string) ? target : nil
        copyRequest += 1
        if copied == nil { model.status = nil; model.error = "写入剪贴板失败，请重试。" }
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
