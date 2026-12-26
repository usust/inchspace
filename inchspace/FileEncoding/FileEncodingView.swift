import SwiftUI

struct FileEncodingView: WorkspacePage {
    @State private var model: FileEncodingModel
    @Environment(\.isEnabled) private var enabled

    init(model: FileEncodingModel? = nil) {
        _model = State(initialValue: model ?? FileEncodingModel())
    }

    var pageContent: some View {
        Group {
            if model.isBusy {
                ProgressView("正在本机检查文件编码…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AppPage(.form) {
                    if let report = model.report {
                        results(FileEncodingDescription(report))
                    } else {
                        if let error = model.errorMessage { AppBanner(error, severity: .error) }
                        introduction
                    }
                }
            }
        }
        .appWindowToolbar(.fileEncoding, subtitle: "只读检查编码格式和零字节，不显示正文") {
            if let report = model.report {
                AppCopyButton("复制摘要", text: { LocalReportArtifact.fileEncoding(report).plainText })
                    .labelStyle(.titleOnly)
                    .disabled(model.isBusy || model.isChoosing)
                    .help("复制不含文件名、路径和文件内容的编码检查摘要")
            }
            Button(model.isBusy ? "取消检查" : "清空", systemImage: "xmark.circle", action: model.clear)
                .labelStyle(.titleOnly)
                .disabled(model.isChoosing || (!model.isBusy && model.report == nil && model.errorMessage == nil))
                .help(model.isBusy ? "停止本次检查" : "清空检查结果，保留原文件")
            Button("选择文件…", systemImage: "doc", action: model.chooseFile)
                .appPrimaryToolbarAction().disabled(model.isBusy || model.isChoosing)
                .help("选择一份本机文件（⌘N）")
        }
        .appCommands {
            if enabled && !model.isBusy && !model.isChoosing {
                AppCommand("选择文件…", key: "n", action: model.chooseFile)
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: model.isChoosing)
        .background { LocalFileWindow { [weak model] in model?.leave() }.allowsHitTesting(false) }
        .onDisappear { model.leave() }
    }

    private var introduction: some View {
        AppSection("文本导入前检查格式") {
            AppCard {
                VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                    Label("选择一个已下载到本机的普通文件，最大 4 MiB。", systemImage: "doc")
                    Label("有字节顺序标记（BOM）时，按标记检查 UTF-8、UTF-16 或 UTF-32。没有标记时仅检查 UTF-8 字节格式。", systemImage: "text.magnifyingglass")
                    Label("查看首个无效序列的位置，分别统计原始零字节和解码后的空字符。", systemImage: "number")
                    Label("不上传、不转码、不修改文件。离开此页时清空结果。", systemImage: "lock")
                }.fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func results(_ description: FileEncodingDescription) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack {
                Text("检查结果").font(AppTokens.sectionTitle).accessibilityAddTraits(.isHeader)
                Spacer()
                AppStatusBadge(description.title, severity: description.severity)
            }
            Text(description.explanation).font(.callout).fixedSize(horizontal: false, vertical: true)
            AppCard {
                VStack(spacing: AppTokens.rowGap) {
                    metric("文件大小", description.byteCount)
                    metric("字节顺序标记（BOM）", description.mark)
                    if let invalid = description.firstInvalid {
                        metric("首个无效序列", invalid).foregroundStyle(.red)
                    }
                    Divider()
                    metric("原始零字节", description.zeroBytes)
                    metric("解码后空字符（U+0000）", description.nullCharacters)
                }.monospacedDigit()
            }
            Label("位置按原文件从第 1 字节起算，包含 BOM。UTF-16 和 UTF-32 中常见零字节，不能仅凭零字节判定为二进制文件。", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.privacySensitive()
    }

    private func metric(_ name: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
            Text(name).font(.callout).fixedSize()
            Spacer(minLength: 0)
            Text(verbatim: value).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
        }.accessibilityElement(children: .combine)
    }
}

/// A description of byte validity, without claiming a source encoding for unmarked files.
struct FileEncodingDescription {
    let title: String
    let explanation: String
    let severity: AppSeverity
    let byteCount: String
    let mark: String
    let firstInvalid: String?
    let zeroBytes: String
    let nullCharacters: String

    init(_ report: FileEncodingReport) {
        byteCount = "\(report.byteCount.formatted()) 字节"
        mark = report.bom?.rawValue ?? "无"
        firstInvalid = report.firstInvalidByte.map { "从第 \($0.formatted()) 字节开始" }
        zeroBytes = "\(report.zeroByteCount.formatted()) 个" + (report.firstZeroByte.map { " · 首个在第 \($0.formatted()) 字节" } ?? "")
        nullCharacters = report.nullScalarCount.map { "\($0.formatted()) 个" } ?? "解码失败，无法统计"

        if report.byteCount == 0 {
            title = "空文件"
            explanation = "文件不含字节，无法根据内容判断编码。"
            severity = .info
        } else if let bom = report.bom {
            if report.byteCount == bom.byteCount {
                title = "仅含 BOM"
                explanation = "文件只有 \(bom.rawValue) 标记，标记后没有正文。"
                severity = .info
            } else if firstInvalid != nil {
                title = "不符合 \(bom.rawValue) 格式"
                explanation = "已按 BOM 指定的编码检查，标记后存在无效序列。未尝试其他编码。"
                severity = .warning
            } else {
                title = "符合 \(bom.rawValue) 格式"
                explanation = "标记后的字节符合 BOM 指定的编码格式。"
                severity = .success
            }
        } else if firstInvalid != nil {
            title = "不符合 UTF-8 字节格式"
            explanation = "没有 BOM，按 UTF-8 检查时遇到无效序列。未推测其他编码。"
            severity = .warning
        } else {
            title = "符合 UTF-8 字节格式"
            explanation = report.isASCII ? "所有字节均在 ASCII 范围内，也符合 UTF-8。无法据此确定原始编码。" : "没有 BOM，字节符合 UTF-8 格式。无法据此确定原始编码。"
            severity = .info
        }
    }
}
