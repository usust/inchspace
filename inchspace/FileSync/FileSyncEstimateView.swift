import AppKit
import SwiftUI

/// This sheet borrows only the byte count. Its speed draft and result never
/// replace those of the standalone calculator or affect the sync request.
struct FileSyncEstimateView: View {
    let bytes: Int64
    let onBack: () -> Void

    var body: some View {
        FileSyncEstimateContent(bytes: bytes, onBack: onBack).id(bytes)
    }
}

private struct FileSyncEstimateContent: View {
    let bytes: Int64
    let onBack: () -> Void
    @State private var model = TransferEstimateModel()
    @State private var active = false
    @FocusState private var editing: Bool

    var body: some View {
        AppEditorSheet("估算用时", subtitle: "按本次完整预览中已知大小的源文件估算，不受预览筛选影响",
                       width: AppTokens.sheetWide, tool: .fileSync) {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                if bytes > 0 {
                    LabeledContent("已知源文件合计") {
                        Text(verbatim: "\(bytes) 字节").monospacedDigit().fontWeight(.medium)
                    }
                    Text("假设这些源文件全部传输。rsync 可能只传输差异，实际用时还会受网络和设备影响。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    input
                    Text("请输入有效速率，最多 6 位小数。1 B = 8 bit，1 MB/s = 8 Mbps。")
                        .font(.caption).foregroundStyle(.secondary)
                    if let error = model.error {
                        AppBanner(error, severity: .error)
                    } else if let output = model.output {
                        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                            Text("预计用时").font(.headline)
                            Text(verbatim: output.durationText).font(.title2.weight(.semibold))
                            Text(verbatim: "向上取整至 \(output.durationSeconds) 秒").foregroundStyle(.secondary)
                        }
                        .monospacedDigit().frame(maxWidth: .infinity, alignment: .leading)
                        .padding(AppTokens.rowGap).appSurface()
                    }
                } else {
                    Text("没有可用于估算的源文件大小。")
                }
                Spacer(minLength: 0)
                Label("只在本机计算，不会测速、连接服务器或启动同步。", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .bottom], AppTokens.compactMargin)
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 324)
        } footer: {
            Button("返回预览", systemImage: "chevron.backward", action: back)
        }
        .searchSheetEscape(perform: back)
        .onAppear {
            model.sizeUnit = .b
            model.sizeBinding.wrappedValue = String(bytes)
            active = true
            editing = bytes > 0
        }
        .onDisappear { retire() }
    }

    private var input: some View {
        @Bindable var model = model
        return HStack(spacing: AppTokens.inlineGap) {
            TextField("有效速率", text: model.speedBinding, prompt: Text("例如 100"))
                .textFieldStyle(.roundedBorder).monospacedDigit().focused($editing)
                .accessibilityLabel("有效速率")
                .id(model.editorID)
            Picker("速率单位", selection: $model.speedUnit) {
                ForEach(TransferEstimateCalculator.SpeedUnit.allCases, id: \.self) { unit in
                    Text(unit.menuTitle).tag(unit)
                }
            }.labelsHidden().fixedSize()
            Button("计算", systemImage: "equal.circle") {
                guard active, !composing else { return }
                model.calculate()
            }
            .buttonStyle(.borderedProminent).keyboardShortcut(.return, modifiers: .command)
            .disabled(!model.canCalculate)
            .help("估算完整传输用时（⌘Return）")
        }
    }

    private var composing: Bool {
        (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
    }

    private func back() {
        guard active, !composing else { return }
        retire()
        onBack()
    }

    private func retire() {
        guard active else { return }
        active = false
        model.reset()
    }
}
