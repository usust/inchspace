import AppKit
import SwiftUI

struct TransferEstimateView: WorkspacePage {
    private let model: TransferEstimateModel
    private let pasteboard: () -> NSPasteboard

    init(model: TransferEstimateModel, pasteboard: @escaping () -> NSPasteboard = { .general }) {
        self.model = model
        self.pasteboard = pasteboard
    }

    var pageContent: some View {
        AppPage(.browser) {
            TransferEstimateForm(model: model, pasteboard: pasteboard)
                .padding(.horizontal, AppTokens.compactMargin)
                .padding(.vertical, AppTokens.rowGap)
                .frame(maxWidth: AppTokens.formWidth, maxHeight: .infinity, alignment: .top)
        }
        .appWindowToolbar(.transferEstimate, subtitle: "按恒定有效速率估算，不测速或传输文件") {
            Button("重置", systemImage: "arrow.counterclockwise", action: model.reset)
                .help("清空两种模式的输入，恢复 GB 和 Mbps，保留当前模式")
        }
        .onDisappear { model.leave() }
    }
}

extension TransferEstimateCalculator.SpeedUnit {
    var menuTitle: String {
        switch self {
        case .mbps: "Mbps（兆比特/秒）"
        case .gbps: "Gbps（吉比特/秒）"
        case .megabytesPerSecond: "MB/s（兆字节/秒）"
        case .mebibytesPerSecond: "MiB/s（二进制兆字节/秒）"
        }
    }
}

private struct TransferEstimateForm: View {
    typealias Calculator = TransferEstimateCalculator
    @Bindable var model: TransferEstimateModel
    let pasteboard: () -> NSPasteboard

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            Picker("计算方式", selection: $model.mode) {
                ForEach(Calculator.Mode.allCases, id: \.self) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()

            inputs.id(model.editorID)
            HStack(spacing: AppTokens.inlineGap) {
                Text("1 B = 8 bit · 1 KB = 1,000 B · 1 KiB = 1,024 B")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("计算", systemImage: "equal.circle") {
                    guard !composing else { return }
                    model.calculate()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!model.canCalculate)
                .help("按当前输入计算（⌘Return）")
            }
            if let error = model.error {
                AppBanner(error, severity: .error)
            } else if let output = model.output {
                result(output, revision: model.revision)
            }
            Text("假设有效速率保持不变。实际用时会受网络波动、传输开销和设备性能影响。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: model.feedback?.id) {
            guard let feedback = model.feedback else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            model.clearFeedback(feedback.id)
        }
    }

    private var inputs: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(spacing: AppTokens.inlineGap) {
                fieldLabel("数据大小")
                number("数据大小", model.sizeBinding, prompt: "例如 1.5")
                Picker("大小单位", selection: $model.sizeUnit) {
                    ForEach(Calculator.SizeUnit.allCases, id: \.self) { unit in
                        Text(unit.rawValue).tag(unit)
                    }
                }.labelsHidden().frame(width: 190, alignment: .leading)
            }
            switch model.mode {
            case .duration:
                HStack(spacing: AppTokens.inlineGap) {
                    fieldLabel("有效速率")
                    number("有效速率", model.speedBinding, prompt: "例如 100")
                    speedUnit("有效速率单位", $model.speedUnit)
                }
                Text("大小和速率最多 6 位小数，数据大小须能换算为整数个字节。")
                    .font(.caption).foregroundStyle(.secondary)
            case .rate:
                HStack(spacing: AppTokens.inlineGap) {
                    fieldLabel("目标时长")
                    number("小时", model.hoursBinding, prompt: "0")
                    Text("小时")
                    number("分钟", model.minutesBinding, prompt: "0")
                    Text("分")
                    number("秒", model.secondsBinding, prompt: "0")
                    Text("秒")
                }
                HStack(spacing: AppTokens.inlineGap) {
                    fieldLabel("结果单位")
                    speedUnit("结果速率单位", $model.targetUnit)
                    Text("时长各栏留空按 0 计，分和秒为 0–59。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding(AppTokens.rowGap)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appSurface()
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).frame(width: 62, alignment: .leading)
    }

    private func number(_ title: String, _ text: Binding<String>, prompt: String) -> some View {
        TextField(title, text: text, prompt: Text(prompt))
            .labelsHidden().textFieldStyle(.roundedBorder).monospacedDigit()
            .accessibilityLabel(title)
    }

    private func speedUnit(_ title: String, _ selection: Binding<Calculator.SpeedUnit>) -> some View {
        Picker(title, selection: selection) {
            ForEach(Calculator.SpeedUnit.allCases, id: \.self) { unit in
                Text(unit.menuTitle).tag(unit)
            }
        }.labelsHidden().frame(width: 190, alignment: .leading)
    }

    private func result(_ output: Calculator.Result, revision: UUID) -> some View {
        let copied = model.feedback?.success == true
        let title = model.feedback.map { $0.success ? "已复制" : "复制失败，请重试" } ?? "复制摘要"
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack {
                Text(output.mode == .duration ? "预计用时" : "所需有效速率").font(.headline)
                Spacer(minLength: 0)
                Button(title, systemImage: copied ? "checkmark" : "doc.on.doc") {
                    guard revision == model.revision, !composing else { return }
                    model.copy(revision: revision, to: pasteboard())
                }
                .buttonStyle(.bordered)
                .help("复制当前输入、估算结果和取整说明")
            }
            if let rate = output.targetRateText, let lowerBound = output.requiredBitsText {
                Text(verbatim: rate).font(.title2.weight(.semibold))
                Text("向上取整至三位小数 · 整 bit/s 下限为 \(lowerBound)")
                Text(verbatim: "\(output.bytes) B · 目标时长 \(output.durationText)").foregroundStyle(.secondary)
            } else {
                Text(verbatim: output.durationText).font(.title2.weight(.semibold))
                Text(verbatim: "\(output.bytes) B · 向上取整至 \(output.durationSeconds) 秒").foregroundStyle(.secondary)
            }
        }
        .font(.callout).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        .padding(AppTokens.rowGap).appSurface()
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }
}
