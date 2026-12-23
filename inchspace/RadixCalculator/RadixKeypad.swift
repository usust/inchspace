import SwiftUI

struct RadixKeypad: View {
    let register: RadixRegister
    let height: CGFloat

    private static let rows = [
        ["⌫", "(", ")", "D", "E", "F", "AC"],
        ["AND", "OR", "XOR", "A", "B", "C", "÷"],
        ["NAND", "NOR", "XNOR", "7", "8", "9", "×"],
        ["NOT", "<<", ">>", "4", "5", "6", "−"],
        ["RoL", "RoR", ">>>", "1", "2", "3", "+"],
        ["mod", "±", "SWAP", "FF", "0", "00", "="]
    ]

    private static let hints = [
        "⌫": "退格", "AC": "清空算式", "AND": "按位与", "OR": "按位或", "XOR": "按位异或",
        "NAND": "按位与非", "NOR": "按位或非", "XNOR": "按位同或", "NOT": "按位取反",
        "<<": "左移指定位数", ">>": "算术右移，保留符号位", ">>>": "逻辑右移，高位补零",
        "RoL": "循环左移一位", "RoR": "循环右移一位", "mod": "取余", "±": "取相反数",
        "SWAP": "反转字节顺序", "=": "计算结果（回车）", "MC": "清除存储", "MR": "读取存储",
        "MS": "存储当前值", "M+": "在存储值上加上当前值", "M−": "从存储值减去当前值"
    ]

    var body: some View {
        VStack(spacing: height < 38 ? 5 : 7) {
            HStack(spacing: 6) {
                ForEach(["MC", "MR", "MS", "M+", "M−"], id: \.self) { key in
                    Button(key) { register.press(key) }
                        .buttonStyle(.borderless).font(.callout.weight(.semibold))
                        .frame(width: 40, height: 24).disabled(!register.accepts(key))
                        .help(Self.hints[key] ?? key).accessibilityLabel(Self.hints[key] ?? key)
                }
                Spacer(minLength: 4)
                if let memory = register.memory {
                    Text("M  \(memory.base.label)  \(memory.result)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .help("存储值 \(memory.base.label)  \(memory.result)")
                }
            }
            ForEach(Self.rows.indices, id: \.self) { row in
                HStack(spacing: 7) {
                    ForEach(0..<7) { column in
                        key(Self.rows[row][column], column: column)
                    }
                }
            }
        }
    }

    private func key(_ key: String, column: Int) -> some View {
        let digit = (3...5).contains(column)
        let accent = column == 6 && key != "AC"
        let large = key == "⌫" || (digit && key.count == 1) || accent
        return Button {
            register.press(key)
        } label: {
            Group {
                if key == "⌫" { Image(systemName: "delete.left") }
                else { Text(key) }
            }
            .font(.system(size: large ? 18 : 13, weight: large ? .medium : .semibold, design: .rounded))
            .lineLimit(1).minimumScaleFactor(0.8)
            .frame(maxWidth: .infinity, minHeight: height)
        }
        .buttonStyle(KeyStyle(digit: digit, accent: accent, equals: key == "="))
        .disabled(!register.accepts(key))
        .accessibilityLabel(Self.hints[key] ?? key).accessibilityIdentifier("radix.key.\(key)")
        .help(Self.hints[key] ?? key)
    }

    private struct KeyStyle: ButtonStyle {
        let digit: Bool
        let accent: Bool
        let equals: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.isFocused) private var focused
        @State private var hover = false

        func makeBody(configuration: Configuration) -> some View {
            let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
            let resting = digit ? AppTokens.surfaceCard : Color.primary.opacity(0.075)
            let background = accent ? Color.accentColor.opacity(equals ? 1 : 0.13) : resting
            configuration.label
                .foregroundStyle(equals ? Color.white : (accent ? Color.accentColor : .primary))
                .background(background, in: shape)
                .overlay {
                    if configuration.isPressed { shape.fill(.primary.opacity(0.10)) }
                    shape.strokeBorder(hover || focused ? Color.accentColor : AppTokens.separator.opacity(0.55),
                                       lineWidth: hover || focused ? 1.25 : 0.5)
                }
                .contentShape(shape).onHover { hover = $0 }.opacity(enabled ? 1 : 0.36)
        }
    }
}

struct RadixBitEditor: View {
    @Bindable var register: RadixRegister
    let columns: Int
    let compact: Bool
    @State private var showingReader = false

    var body: some View {
        let slice = RadixBitSlice(register)
        VStack(alignment: .leading, spacing: compact ? 6 : 9) {
            HStack(spacing: AppTokens.inlineGap) {
                Button {
                    register.showsBits.toggle()
                } label: {
                    Label("二进制位", systemImage: register.showsBits ? "chevron.down" : "chevron.right")
                        .font(.headline).contentShape(Rectangle())
                }
                .buttonStyle(.plain).fixedSize().help(register.showsBits ? "收起位编辑器" : "展开位编辑器")
                ViewThatFits(in: .horizontal) {
                    Text("\(register.width) 位中有 \(register.bits.nonzeroBitCount) 位为 1")
                    Text("\(register.bits.nonzeroBitCount) 位为 1")
                    Color.clear.frame(width: 0, height: 0)
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 0)
                Button("读取位段…") { showingReader = true }
                    .fixedSize().disabled(slice == nil)
                    .help(slice == nil ? "请先完成有效的整数算式" : "从当前值中读取一段连续的二进制位")
                    .accessibilityIdentifier("radix.bit.read")
                    .popover(isPresented: $showingReader) {
                        if let slice { RadixBitReader(register: register, selection: slice) }
                    }
                    .onChange(of: slice) { showingReader = false }
                if register.showsBits {
                    Button("全置 0") { register.display(0) }
                    Button("全置 1") { register.display(register.word.mask) }
                }
            }
            .controlSize(.small)
            if register.showsBits {
                let rowWidth = min(register.width, columns)
                ForEach(0..<(register.width / rowWidth), id: \.self) { row in
                    HStack(spacing: 10) {
                        ForEach(0..<(rowWidth / 8), id: \.self) { group in
                            let high = register.width - 1 - row * rowWidth - group * 8
                            HStack(spacing: 2) {
                                ForEach(0..<8) { offset in bit(high - offset) }
                            }
                        }
                    }
                }
            }
        }
        .padding(.vertical, compact ? 8 : 12).padding(.horizontal, 14).appSurface()
    }

    private func bit(_ index: Int) -> some View {
        let on = register.bits & (1 << index) != 0
        return Button {
            register.flip(index)
        } label: {
            VStack(spacing: 2) {
                Text(on ? "1" : "0").font(.system(.body, design: .monospaced, weight: .semibold))
                    .foregroundStyle(on ? Color.white : Color.secondary)
                    .frame(maxWidth: .infinity, minHeight: compact ? 22 : 26)
                    .background(on ? Color.accentColor : AppTokens.surfaceHover, in: .rect(cornerRadius: 4))
                Text(verbatim: String(index)).font(.system(size: 11).monospacedDigit()).foregroundStyle(.secondary)
            }.contentShape(Rectangle())
        }
        .buttonStyle(.plain).help("翻转第 \(index) 位")
        .accessibilityLabel("第 \(index) 位").accessibilityValue(on ? "1" : "0")
        .accessibilityIdentifier("radix.bit.\(index)")
    }
}
