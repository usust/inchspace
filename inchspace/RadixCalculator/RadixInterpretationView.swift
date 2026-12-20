import SwiftUI

struct RadixInterpretationView: View {
    @Bindable var calculator: RadixCalculator
    let stacked: Bool

    var body: some View {
        let result = Result {
            try RadixInterpretation(calculator.rawInput, radix: calculator.inputRadix,
                                    width: calculator.inputWidth, littleEndian: calculator.littleEndian)
        }
        VStack(alignment: .leading, spacing: 16) {
            AppCard {
                VStack(alignment: .leading, spacing: 12) {
                    options
                    RadixNumberField(label: "原始数据", prompt: "粘贴二进制位串或十六进制字节，如 0x3F800000", text: $calculator.rawInput)
                        .accessibilityIdentifier("radix.raw.input")
                    switch result {
                    case .success(let reading): bytes(reading)
                    case .failure(let error):
                        if !calculator.rawInput.isEmpty {
                            Label(error.localizedDescription, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                        } else {
                            Text("保留前导零。自动模式将只含 0 和 1 的输入读作二进制，可手动指定 HEX。")
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if case .success(let reading) = result {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "lightbulb.fill").foregroundStyle(.orange).font(.title3)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(reading.hint).fontWeight(.medium)
                        Text("同一组位有多种合法解释。确认类型还需要数据来源或字段定义。")
                            .foregroundStyle(.secondary).font(.callout)
                    }
                }
                .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
                let layout = stacked ? AnyLayout(VStackLayout(spacing: 16)) : AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                layout {
                    candidates(reading)
                    if let number = reading.floatingPoint { fields(number) }
                }
            }
        }
    }

    private var options: some View {
        HStack(spacing: 12) {
            Picker("输入进制", selection: $calculator.inputRadix) {
                Text("自动").tag(0)
                Text("BIN").tag(2)
                Text("HEX").tag(16)
            }
            .labelsHidden().pickerStyle(.segmented).frame(width: 168)
            .help("自动模式将仅含 0 和 1 的输入或 0b 前缀读作二进制，其他数据按十六进制读取")
            Picker("字长", selection: $calculator.inputWidth) {
                Text("自动").tag(0)
                ForEach([8, 16, 32, 64], id: \.self) { Text("\($0) 位").tag($0) }
            }
            .fixedSize().help("根据前导零在内的输入长度确定字长，也可指定字长")
            Picker("字节序", selection: $calculator.littleEndian) {
                Text("大端").tag(false)
                Text("小端").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 114)
            .help("大端按输入顺序读取，小端将字节顺序逆转，字节内的位序保持不变")
            Spacer(minLength: 4)
            Menu("示例") {
                Button("Float32  ·  1.0") { calculator.read("00111111 10000000 00000000 00000000") }
                Button("小端  ·  1.0") { calculator.read("00 00 80 3F", littleEndian: true) }
                Button("补码  ·  −1") { calculator.read("1111 1111") }
                Button("Float64  ·  负零") { calculator.read("0x8000000000000000") }
                Button("Float32  ·  NaN") { calculator.read("0x7FC00000") }
                Button("ASCII  ·  Hi") { calculator.read("0x4869") }
                Button("UTF-8  ·  中") { calculator.read("E4 B8 AD") }
            }.fixedSize()
        }
    }

    private func bytes(_ reading: RadixInterpretation) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("\(reading.radix == 2 ? "BIN" : "HEX") · \(reading.width) 位 · \(calculator.littleEndian ? "小端" : "大端")读取")
                        .foregroundStyle(.secondary)
                    if reading.padding > 0 {
                        Text("读取前左侧补了 \(reading.padding) 个 0").foregroundStyle(Color.radixWarning)
                    }
                }.font(.callout)
                HStack(spacing: 6) {
                    Text(reading.bytes).font(.system(.title3, design: .monospaced, weight: .medium)).textSelection(.enabled)
                    RadixCopy("解读后的十六进制字节", "0x" + reading.bytes)
                }
            }
            Spacer(minLength: 0)
            Button("用整数计算", systemImage: "arrow.up.right") { calculator.load(reading) }
                .buttonStyle(WorkspaceOutlineButtonStyle()).help("保留解读后的位模式和字长，以十六进制继续计算")
        }
    }

    private func candidates(_ reading: RadixInterpretation) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: 12) {
                Text("候选类型").font(AppTokens.sectionTitle)
                ForEach(reading.candidates) { candidate in
                    Divider()
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(candidate.title).font(.headline.monospaced())
                            Text(candidate.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 2)
                        Text(verbatim: candidate.value)
                            .font(.system(size: 16, weight: .medium, design: .monospaced))
                            .lineLimit(1).minimumScaleFactor(0.75).textSelection(.enabled)
                        RadixCopy(candidate.title, candidate.value)
                    }
                }
                if reading.width == 8 {
                    Text("要查看 IEEE 754 浮点数，请选择 16、32 或 64 位字长。")
                        .foregroundStyle(.secondary).font(.callout)
                }
            }
        }
    }

    private func fields(_ number: RadixFloat) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Float\(number.width) 位分解").font(AppTokens.sectionTitle)
                    Spacer()
                    Text(number.classification).foregroundStyle(.secondary)
                }
                Divider()
                HStack {
                    RadixFloatFields(number: number)
                    Spacer(minLength: 0)
                    RadixCopy("完整位串", number.binary)
                }
                Divider()
                LabeledContent("符号", value: number.sign == "1" ? "1  ·  负" : "0  ·  正")
                let exponent = Int(number.exponent, radix: 2) ?? 0
                let bias = (1 << (number.exponent.count - 1)) - 1
                LabeledContent("指数编码", value: "\(exponent)  ·  偏置 \(bias)")
                if exponent <= 2 * bias && (exponent > 0 || number.fraction.contains("1")) {
                    LabeledContent("实际指数", value: String(max(exponent, 1) - bias))
                }
                LabeledContent("存储值") {
                    Text(number.storedValue).monospaced().textSelection(.enabled)
                        .help(number.exactValue)
                }
                if number.isFinite {
                    Button("按浮点值转换小数", systemImage: "arrow.up.right") { calculator.convert(number) }
                        .buttonStyle(.borderless).help("用完整存储值计算带小数点的二进制表示")
                }
            }
        }
    }
}
