import SwiftUI

struct RadixFractionView: View {
    @Bindable var calculator: RadixCalculator
    private var decimal: Bool { calculator.fractionRadix == 10 }

    var body: some View {
        let result = Result { try RadixFraction(calculator.fractionInput, radix: calculator.fractionRadix, precision: calculator.precision) }
        VStack(alignment: .leading, spacing: 18) {
            AppCard {
                VStack(alignment: .leading, spacing: 12) {
                    options
                    RadixNumberField(label: decimal ? "十进制数" : "二进制数", prompt: decimal ? "例如 -10.625" : "例如 -1010.101",
                                     text: $calculator.fractionInput)
                        .accessibilityIdentifier("radix.fraction.input")
                    switch result {
                    case .success(let fraction): output(fraction)
                    case .failure(let error):
                        if !calculator.fractionInput.isEmpty {
                            Label(error.localizedDescription, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        }
                    }
                }
            }
            if case .success(let fraction) = result {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("IEEE 754 浮点编码").font(AppTokens.sectionTitle)
                        Text("按原始数值分别编码，点击存储值查看完整精度。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(fraction.floats, id: \.width) { number in
                        RadixEncodingRow(number: number) { calculator.inspect(number.bits, width: number.width) }
                    }
                }
            }
        }
    }

    private var options: some View {
        HStack(spacing: 10) {
            Picker("转换方向", selection: $calculator.fractionRadix) {
                Text("十进制 → 二进制").tag(10)
                Text("二进制 → 十进制").tag(2)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 266)
            Spacer(minLength: 6)
            if decimal {
                Picker("小数位上限", selection: $calculator.precision) {
                    ForEach([8, 16, 32, 64, 128], id: \.self) { Text("\($0) 位").tag($0) }
                }
                .fixedSize().help("普通二进制小数最多显示的位数，不影响浮点编码")
            }
            Menu("示例") {
                ForEach(decimal ? ["10.625", "-0.0", "0.1", "65520"] : ["1010.101", "-0.0", "0.00011", "-101.01"], id: \.self) { example in
                    Button(example) { calculator.fractionInput = example }
                }
            }.fixedSize()
        }
    }

    private func output(_ fraction: RadixFraction) -> some View {
        let output = decimal ? fraction.binary : fraction.decimal
        let outputLabel = decimal ? "二进制小数" : "十进制小数"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                Text(outputLabel).font(.headline)
                if fraction.exact {
                    Label("精确", systemImage: "checkmark.circle").foregroundStyle(.green).font(.callout)
                } else {
                    Label("近似值，已截断至小数点后 \(calculator.precision) 位", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Color.radixWarning).font(.callout)
                }
                Spacer()
                Button("反向转换", systemImage: "arrow.left.arrow.right") { calculator.reverse(fraction) }
                    .buttonStyle(.borderless).help("将当前输出作为输入，反向转换")
                RadixCopy("转换结果", output)
            }
            outputValue(output, identifier: "radix.fraction.output")
            HStack(spacing: 10) {
                Text("十六进制数值").font(.headline)
                Spacer()
                RadixCopy("十六进制数值", fraction.hexadecimal)
            }
            outputValue(fraction.hexadecimal, identifier: "radix.fraction.hexadecimal")
        }
    }

    @ViewBuilder
    private func outputValue(_ value: String, identifier: String? = nil) -> some View {
        let text = Text(verbatim: value)
            .font(.system(size: value.count > 50 ? 15 : 22, weight: .medium, design: .monospaced))
            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        if let identifier {
            text.accessibilityIdentifier(identifier)
        } else {
            text
        }
    }
}

private struct RadixEncodingRow: View {
    let number: RadixFloat
    let inspect: () -> Void
    @State private var showsStoredValue = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Text("Float\(number.width)").font(.headline.monospaced())
                Text(number.classification).font(.callout).foregroundStyle(.secondary)
                if let rounding = number.rounding {
                    Text(rounding).font(.callout.weight(.medium)).foregroundStyle(Color.radixWarning)
                }
                Spacer()
                Button("查看类型", systemImage: "arrow.up.right", action: inspect)
                    .buttonStyle(.borderless).help("按不同类型解读 Float\(number.width) 的原始位")
            }
            HStack(spacing: 10) {
                Text("存储值").font(.callout).foregroundStyle(.secondary)
                Button(number.storedValue) { showsStoredValue = true }
                    .font(.body.monospaced().weight(.medium)).buttonStyle(.plain)
                    .textSelection(.disabled).help("查看并复制实际存储的完整数值")
                    .popover(isPresented: $showsStoredValue) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Float\(number.width) 的完整存储值").font(.headline)
                                Spacer()
                                RadixCopy("完整存储值", number.exactValue)
                            }
                            Text(number.exactValue).monospaced().textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                        }.padding().frame(width: 380)
                    }
                Spacer()
                Text("存储位模式").font(.callout).foregroundStyle(.secondary)
                Text(number.hex).font(.body.monospaced()).textSelection(.enabled)
                RadixCopy("十六进制编码", number.hex)
            }
            HStack {
                RadixFloatFields(number: number)
                Spacer(minLength: 4)
                RadixCopy("二进制编码", number.binary)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 12).appSurface()
    }
}
