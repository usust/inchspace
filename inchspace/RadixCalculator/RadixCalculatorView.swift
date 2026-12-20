import AppKit
import SwiftUI

struct RadixCalculatorView: WorkspacePage {
    @Bindable var calculator: RadixCalculator

    var pageContent: some View {
        AppPage(.workspace) {
            GeometryReader { geometry in
                ScrollView {
                    Group {
                        switch calculator.page {
                        case .integer:
                            RadixIntegerView(calculator: calculator, size: geometry.size)
                        case .fraction:
                            RadixFractionView(calculator: calculator)
                        case .interpretation:
                            RadixInterpretationView(calculator: calculator, stacked: geometry.size.width < 800)
                        }
                    }
                    .padding(.horizontal, AppTokens.compactMargin)
                    .padding(.vertical, geometry.size.height < 550 ? 10 : AppTokens.cardPadding)
                    .frame(maxWidth: AppTokens.browserWidth).frame(maxWidth: .infinity)
                }
                .id(calculator.page)
            }
        }
        .appWindowToolbar(.radixCalculator) {
            Picker("计算模式", selection: $calculator.page) {
                ForEach(RadixCalculator.Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().controlSize(.large).fixedSize()
            .accessibilityIdentifier("radix.mode")
        }
        .appCommands {
            for page in RadixCalculator.Page.allCases {
                AppCommand(page.rawValue) { calculator.page = page }
            }
        }
    }
}

struct RadixCopy: View {
    let name: String
    let value: String
    @State private var copied = false

    init(_ name: String, _ value: String) {
        self.name = name
        self.value = value
    }

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(value, forType: .string)
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc")
                .foregroundStyle(copied ? Color.green : .secondary)
                .frame(width: 24, height: 24).contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(copied ? "已复制" : "复制\(name)")
        .accessibilityLabel("复制\(name)")
        .onChange(of: value) { copied = false }
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(1.5))
            if !Task.isCancelled { copied = false }
        }
    }
}

/// Paste explicitly replaces the field. Native text editing still supports insertion with ⌘V.
struct RadixPaste: View {
    let paste: (String) -> Void
    @State private var empty = false

    var body: some View {
        Button("粘贴并替换输入", systemImage: "doc.on.clipboard") {
            guard let input = NSPasteboard.general.string(forType: .string), !input.isEmpty else {
                empty = true
                return
            }
            paste(input.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        .labelStyle(.iconOnly).buttonStyle(.borderless).help("粘贴并替换输入")
        .popover(isPresented: $empty) { Text("剪贴板中没有文本").padding() }
    }
}

struct RadixNumberField: View {
    let label: String
    let prompt: String
    @Binding var text: String
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: AppTokens.inlineGap) {
            TextField(label, text: $text, prompt: Text(prompt))
                .textFieldStyle(.plain).font(.system(size: text.count > 40 ? 15 : 20, weight: .medium, design: .monospaced))
                .autocorrectionDisabled().focused($focused)
            if !text.isEmpty {
                Button("清空输入", systemImage: "xmark.circle.fill") { text = ""; focused = true }
                    .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary).help("清空输入")
            }
            Divider().frame(height: 18)
            RadixPaste { text = $0 }
        }
        .padding(.horizontal, 12).frame(minHeight: 44)
        .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
        .overlay {
            RoundedRectangle(cornerRadius: AppTokens.radiusControl)
                .strokeBorder(focused ? Color.accentColor : AppTokens.separator.opacity(0.6), lineWidth: focused ? 1.5 : 0.5)
                .allowsHitTesting(false)
        }
    }
}

extension RadixFloat {
    var hex: String { "0x" + RadixInteger(width: width, signed: false).format(bits, radix: 16, padded: true) }
    var binary: String { sign + exponent + fraction }
}

struct RadixFloatFields: View {
    let number: RadixFloat
    @Environment(\.colorScheme) private var scheme

    private var signColor: Color { scheme == .dark ? .pink : Color(red: 0.75, green: 0.10, blue: 0.31) }
    private var fractionColor: Color { scheme == .dark ? .teal : Color(red: 0.00, green: 0.41, blue: 0.45) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                legend("符号", 1, signColor)
                legend("指数", number.exponent.count, .radixWarning)
                legend("尾数", number.fraction.count, fractionColor)
            }
            .font(.callout)
            let sign = Text(number.sign).foregroundColor(signColor)
            let exponent = Text(number.exponent).foregroundColor(.radixWarning)
            let fraction = Text(number.fraction.groupedDigits(4)).foregroundColor(fractionColor)
            Text("\(sign) \(exponent) \(fraction)")
                .font(.system(.body, design: .monospaced, weight: .semibold))
                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel("符号 \(number.sign)，指数 \(number.exponent)，尾数 \(number.fraction)")
        }
    }

    private func legend(_ name: String, _ count: Int, _ color: Color) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("\(name) \(count) 位").foregroundStyle(.secondary)
        }
    }
}

extension Color {
    static let radixWarning = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? .systemOrange : NSColor(srgbRed: 0.66, green: 0.33, blue: 0.02, alpha: 1)
    })
}
