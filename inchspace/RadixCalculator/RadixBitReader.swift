import SwiftUI

struct RadixBitReader: View {
    let register: RadixRegister
    @State var selection: RadixBitSlice
    @Environment(\.dismiss) private var dismiss
    @State private var copied: RadixBitSlice.Format?
    @State private var copyGeneration = 0

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Text("读取位段").font(AppTokens.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if selection.isCurrent(register) {
                HStack {
                    Text("0x" + register.digits(.hex)).font(.body.monospaced().weight(.medium))
                    Spacer()
                    Text("\(selection.width) 位 · 最低位编号为 0").foregroundStyle(.secondary)
                }
                HStack(spacing: AppTokens.rowGap) {
                    control("起始位", value: Binding(get: { selection.start }, set: { selection.setStart($0) }),
                            range: 0...(selection.width - 1))
                    control("位数", value: Binding(get: { selection.count }, set: { selection.setCount($0) }),
                            range: 1...(selection.width - selection.start))
                    Spacer(minLength: 0)
                    Button("全部位") { selection.selectAll() }
                        .help("从第 0 位读取完整字长")
                }
                .controlSize(.small)
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    Text("位段 [\(selection.end):\(selection.start)] · \(selection.count) 位")
                        .font(.headline.monospacedDigit())
                        .accessibilityLabel("第 \(selection.end) 位至第 \(selection.start) 位，共 \(selection.count) 位")
                    ForEach(RadixBitSlice.Format.allCases, id: \.self) { format in
                        Divider()
                        result(format, displayed: selection)
                    }
                }
                .padding(AppTokens.rowGap).appSurface()
                Text("复制时去除分组空格，保留前导零。不会修改算式。")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("输入或字长已变化，请重新打开位段。")
            }
        }
        .padding(AppTokens.cardPadding).frame(width: 412)
        .onChange(of: selection) { copied = nil }
        .task(id: copyGeneration) {
            guard copied != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)); copied = nil } catch { }
        }
    }

    private func control(_ title: String, value: Binding<Int>, range: ClosedRange<Int>) -> some View {
        HStack(spacing: 4) {
            Picker(title, selection: value) {
                ForEach(range, id: \.self) { Text("\($0)").tag($0) }
            }.fixedSize().monospacedDigit()
            Stepper(title, value: value, in: range)
                .labelsHidden().accessibilityLabel(title).accessibilityValue("\(value.wrappedValue)")
        }
    }

    private func result(_ format: RadixBitSlice.Format, displayed: RadixBitSlice) -> some View {
        let raw = displayed.text(format)
        let value = format == .binary ? raw.groupedDigits(32).split(separator: " ").map {
            String($0).groupedDigits(4)
        }.joined(separator: "\n") : raw
        return HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(format.rawValue).font(.caption).foregroundStyle(.secondary)
                Text(verbatim: value).font(.body.monospaced()).fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel(raw)
            }
            Spacer(minLength: 0)
            Button {
                guard selection.copy(format, displayed: displayed, from: register, to: .general) else { return }
                copied = format
                copyGeneration += 1
                AccessibilityNotification.Announcement("已复制\(format.rawValue)").post()
            } label: {
                Image(systemName: copied == format ? "checkmark" : "doc.on.doc")
                    .foregroundStyle(copied == format ? Color.green : .secondary)
                    .frame(width: 24, height: 24).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(copied == format ? "已复制" : "复制\(format.rawValue)")
            .accessibilityLabel("复制位段\(format.rawValue)")
        }
    }
}
