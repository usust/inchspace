import AppKit
import SwiftUI

private struct RadixExpressionField: NSViewRepresentable {
    let register: RadixRegister

    final class ExpressionCell: NSTextFieldCell {
        lazy var editor = LiteralFieldEditor(allowsUndo: true)
        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }

    func makeCoordinator() -> Coordinator { Coordinator(register) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = ExpressionCell(textCell: "")
        field.cell = cell
        field.isEditable = true
        field.isSelectable = true
        field.isBezeled = false
        field.isBordered = false
        field.drawsBackground = false
        field.usesSingleLineMode = true
        field.isAutomaticTextCompletionEnabled = false
        field.alignment = .right
        field.placeholderString = "0"
        field.setAccessibilityLabel("整数或表达式")
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        cell.editor.onSubmit = { [weak field, weak coordinator = context.coordinator] in
            guard let field, let coordinator else { return }
            coordinator.register.calculate()
            coordinator.refresh(field)
        }
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.register = register
        field.isEnabled = context.environment.isEnabled
        let size: CGFloat = register.expression.count > 32 ? 18 : 28
        if field.font?.pointSize != size { field.font = .monospacedSystemFont(ofSize: size, weight: .medium) }
        context.coordinator.refresh(field)
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var register: RadixRegister
        init(_ register: RadixRegister) { self.register = register }

        // A keypad action or typed '=' can replace the entire expression. Keep
        // AppKit's insertion point after the result, leaving ordinary edits alone.
        func refresh(_ field: NSControl) {
            let editor = field.currentEditor() as? NSTextView
            guard editor?.hasMarkedText() != true, field.stringValue != register.expression else { return }
            field.stringValue = register.expression
            editor?.setSelectedRange(NSRange(location: register.expression.utf16.count, length: 0))
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            register.edit(field.stringValue)
            refresh(field)
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard !textView.hasMarkedText(), command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            register.press("AC")
            refresh(control)
            return true
        }
    }
}

struct RadixIntegerView: View {
    let calculator: RadixCalculator
    let size: CGSize
    private var register: RadixRegister { calculator.register }
    private var compact: Bool { size.height < 550 }
    @FocusState private var editing: Bool
    @State private var historyVisible = false
    @State private var helpVisible = false

    var body: some View {
        let keypad = RadixKeypad(register: register, height: compact ? 34 : min(50, max(38, (size.height - 360) / 6)))
        VStack(spacing: compact ? 8 : 14) {
            settings
            display
            if size.width < 700 {
                keypad
                conversions
            } else {
                HStack(spacing: 14) {
                    conversions.frame(width: min(AppTokens.browserWidth - 40, size.width - 40) * 0.37)
                    keypad
                }
            }
            RadixBitEditor(register: register, columns: size.width < 780 ? 16 : 32, compact: compact)
        }
        .onAppear { editing = true }
    }

    private var settings: some View {
        HStack(spacing: compact ? 7 : 10) {
            Text("字长").fontWeight(.medium)
            Picker("字长", selection: Binding(get: { register.width }, set: register.setWidth)) {
                ForEach([8, 16, 32, 64], id: \.self) { Text("\($0) 位").tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("radix.width")
            if size.width >= 690 { Text("\(register.width / 8) 字节").foregroundStyle(.secondary).monospacedDigit() }
            Divider().frame(height: 16)
            Picker("符号模式", selection: Binding(get: { register.signed }, set: register.setSigned)) {
                Text("有符号").tag(true)
                Text("无符号").tag(false)
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            .accessibilityIdentifier("radix.signed")
            Spacer(minLength: 0)
            Button("历史记录", systemImage: "clock.arrow.circlepath") { historyVisible.toggle() }
                .buttonStyle(.borderless).popover(isPresented: $historyVisible, arrowEdge: .bottom) { history }
                .help("查看本次使用的最近 50 条计算记录")
            Button("运算规则", systemImage: "questionmark.circle") { helpVisible.toggle() }
                .buttonStyle(.plain).labelStyle(.iconOnly).font(.title3).foregroundStyle(.secondary)
                .help("输入格式与运算规则").popover(isPresented: $helpVisible) { help }
        }
        .lineLimit(1)
    }

    private var display: some View {
        HStack(spacing: 14) {
            Menu {
                ForEach(RadixBase.allCases, id: \.self) { base in
                    Button("\(base.label)    \(base.title)") { register.useBase(base) }
                }
            } label: {
                Text(register.base.label).font(.system(.headline, design: .monospaced))
            }
            .menuStyle(.borderlessButton).fixedSize().foregroundStyle(Color.accentColor)
            .help("选择输入进制")
            Divider().frame(height: 32)
            VStack(alignment: .trailing, spacing: 3) {
                status.font(.callout).lineLimit(1).truncationMode(.middle)
                RadixExpressionField(register: register)
                    .frame(height: 33)
                    .focused($editing).accessibilityIdentifier("radix.expression")
            }
            RadixPaste { register.replace($0) }
        }
        .padding(.horizontal, 16).padding(.vertical, compact ? 6 : 10)
        .appSurface()
        .overlay {
            if editing {
                RoundedRectangle(cornerRadius: AppTokens.radiusCard)
                    .strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var status: some View {
        if let error = register.error, !register.pending {
            Label(error, systemImage: "exclamationmark.circle").foregroundStyle(.red).help(error)
        } else if let warning = register.warning {
            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(Color.radixWarning)
        } else if !register.previous.isEmpty {
            Text(register.previous).monospaced().foregroundStyle(.secondary).help(register.previous)
        } else if register.expression.isEmpty {
            Text("输入整数或算式，按回车计算").foregroundStyle(.secondary)
        } else {
            let sign = register.signed ? (register.word.mask >> 1) + 1 : 0
            let min = register.word.format(sign, radix: 10)
            let max = register.word.format(register.word.mask ^ sign, radix: 10)
            Text("范围  \(min) … \(max)").monospacedDigit().foregroundStyle(.secondary)
        }
    }

    private var conversions: some View {
        VStack(spacing: 6) {
            HStack {
                Text(register.isValid ? "进制换算" : "上次有效值").font(.headline)
                Spacer()
                Button("推测类型", systemImage: "arrow.up.right") {
                    calculator.inspect(register.bits, width: register.width)
                }
                .buttonStyle(.borderless).disabled(!register.isValid)
                .help("将当前 \(register.width) 位作为原始数据解读")
            }
            .padding(.horizontal, 6).padding(.bottom, 2)
            ForEach(RadixBase.allCases, id: \.self) { base in
                baseRow(base)
            }
        }
        .padding(10).appSurface()
    }

    private func baseRow(_ base: RadixBase) -> some View {
        let active = register.base == base
        let digits = register.digits(base)
        let display: String = switch base {
        case .decimal: digits
        case .octal: digits.groupedDigits(3)
        case .hex: digits.groupedDigits(4)
        case .binary:
            digits.groupedDigits(size.width < 980 && size.width >= 700 ? 16 : 32)
                .split(separator: " ").map { String($0).groupedDigits(4) }.joined(separator: "\n")
        }
        let shape = RoundedRectangle(cornerRadius: AppTokens.radiusControl)
        return HStack(spacing: 4) {
            Button {
                register.useBase(base)
                editing = true
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 7) {
                        Text(base.label).font(.system(.callout, design: .monospaced, weight: .bold))
                        Text(base.title).font(.caption)
                    }
                    .foregroundStyle(active ? Color.accentColor : .secondary)
                    Text(display).font(.system(size: base == .binary ? 12 : 15, weight: .medium, design: .monospaced))
                        .lineLimit(base == .binary ? 4 : 2).minimumScaleFactor(0.82)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 39, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("切换到\(base.title)输入")
            .accessibilityIdentifier("radix.base.\(base.label)")
            .accessibilityAddTraits(active ? .isSelected : [])
            RadixCopy(base.title, base == .hex ? "0x" + digits : digits)
        }
        .padding(.leading, 10).padding(.trailing, 6).padding(.vertical, compact ? 2 : 5)
        .background(active ? Color.accentColor.opacity(0.10) : AppTokens.surfaceInset, in: shape)
        .overlay { if active { shape.strokeBorder(Color.accentColor.opacity(0.35)).allowsHitTesting(false) } }
    }

    private var history: some View {
        VStack(spacing: 10) {
            HStack {
                Text("计算记录").font(.headline)
                Spacer()
                Button("清空记录", role: .destructive) { register.clearHistory() }.disabled(register.history.isEmpty)
            }
            if register.history.isEmpty {
                Text("按回车或等号后，算式和结果会保存在本次会话中。")
                    .foregroundStyle(.secondary).padding(.vertical, 12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(register.history) { item in
                            HStack {
                                Button {
                                    register.recall(item)
                                    historyVisible = false
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("\(item.word.width) 位 · \(item.word.signed ? "有符号" : "无符号") · \(item.base.label)")
                                            .font(.caption).foregroundStyle(.secondary)
                                        Text("\(item.expression) = \(item.result)").monospaced().lineLimit(2)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(6)
                                }
                                .buttonStyle(AppCardButtonStyle()).help("恢复算式的结果及字长、符号和进制设置")
                                RadixCopy("计算结果", item.result)
                            }
                        }
                    }
                }.frame(height: min(330, CGFloat(register.history.count) * 64))
            }
        }
        .padding().frame(width: 360)
    }

    private var help: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("输入与运算").font(.headline)
            Text("点击换算结果切换输入进制。可混用 0x、0b、0o 前缀，用空格或下划线分组。十六进制输入中 0B 是数字，二进制前缀请用小写 0b。")
            Text("按括号、单目运算、乘除和取余、加减、移位、与、异或、或的顺序求值。整数除法向零截断。溢出时保留低位。")
            Text("<< 左移，>> 保留符号位右移，>>> 补零右移。RoL 和 RoR 将移出的位放回另一端，按键每次循环一位，也可输入 ROL(0x81, 3)。SWAP 将字节逆序。")
            Text("MS 保存，MR 读取，MC 清除，M+ 和 M− 累加和累减。AC 仅清空当前算式。")
        }
        .fixedSize(horizontal: false, vertical: true).padding().frame(width: 360)
    }
}
