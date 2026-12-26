import AppKit
import SwiftUI

struct ImageMetadataView: WorkspacePage {
    @State private var model: ImageMetadataModel
    @Environment(\.isEnabled) private var enabled

    init(model: ImageMetadataModel? = nil) {
        _model = State(initialValue: model ?? ImageMetadataModel())
    }

    var pageContent: some View {
        AppPage(.browser) {
            if model.isBusy {
                ProgressView("正在本机检查图片元数据…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report = model.report {
                ImageMetadataResults(report: report).disabled(model.isChoosing)
            } else {
                introduction
            }
        }
        .appWindowToolbar(.imageMetadata, subtitle: "本机只读检查，不显示字段值") {
            if let report = model.report {
                AppCopyButton("复制摘要", text: { LocalReportArtifact.imageMetadata(report).plainText })
                    .labelStyle(.titleOnly)
                    .disabled(model.isBusy || model.isChoosing)
                    .help("复制不含文件名、路径和元数据字段值的聚合摘要")
            }
            Button(model.isBusy ? "取消检查" : "清空", systemImage: "xmark.circle", action: model.clear)
                .labelStyle(.titleOnly)
                .disabled(model.isChoosing || (!model.isBusy && model.report == nil && model.errorMessage == nil))
                .help(model.isBusy ? "停止本次检查" : "清空检查结果，保留原文件")
            Button("选择图片…", systemImage: "photo", action: model.chooseImage)
                .appPrimaryToolbarAction().disabled(model.isBusy || model.isChoosing)
                .help("选择一张本机图片（⌘N）")
        }
        .appCommands {
            if enabled && !model.isBusy && !model.isChoosing {
                AppCommand("选择图片…", key: "n", action: model.chooseImage)
            }
        }
        .preference(key: WorkspaceEditorPresented.self, value: model.isChoosing)
        .background { LocalFileWindow { [weak model] in model?.leave() }.allowsHitTesting(false) }
        .onDisappear { model.leave() }
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                if let error = model.errorMessage { AppBanner(error, severity: .error) }
                AppSection("分享图片前检查元数据") {
                    AppCard {
                        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                            Label("选择一张本机单帧图片，支持 PNG、JPEG 和 HEIC。文件不超过 64 MiB，每边最多 16,000 像素，总计不超过 2,400 万像素。", systemImage: "photo")
                            Label("查看定位、日期时间、设备、作者与版权、说明与注释这五类信息的检查结果。", systemImage: "list.bullet")
                            Label("不上传或修改图片，不保存字段值。离开本页会清空结果。", systemImage: "lock")
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                    ImageMetadataScope()
                }
            }
            .padding(AppTokens.compactMargin).frame(maxWidth: AppTokens.formWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct ImageMetadataScope: View {
    var body: some View {
        Label("仅检查系统可读的常见字段，不识别画面中的人脸或地点。“未发现”不保证图片没有隐私信息，也不能证明文件完整。", systemImage: "info.circle")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

private struct ImageMetadataResults: View {
    typealias Category = ImageMetadataReport.Category
    let report: ImageMetadataReport
    @State private var expanded: Category?

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            HStack(alignment: .firstTextBaseline) {
                Text(report.format.rawValue).font(.headline)
                Text("\(report.width) × \(report.height) 像素")
                Text("· \(report.byteCount) 字节")
            }.monospacedDigit().accessibilityElement(children: .combine)
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Category.allCases) { category in
                            if category != .location { Divider() }
                            row(category).id(category)
                        }
                    }.padding(.horizontal, AppTokens.rowGap).appSurface()
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: expanded) { _, category in
                    if let category { proxy.scrollTo(category) }
                }
            }
            ImageMetadataScope()
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
        .frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
        .privacySensitive()
    }

    private func row(_ category: Category) -> some View {
        let item = ImageMetadataCategoryDescription(category, status: report.status(category))
        let open = expanded == category
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                expanded = open ? nil : category
            } label: {
                HStack(spacing: AppTokens.inlineGap) {
                    Image(systemName: item.symbol).frame(width: 22).foregroundStyle(.secondary)
                    Text(category.rawValue).font(.body.weight(.medium))
                    Spacer()
                    AppStatusBadge(item.status.rawValue, severity: item.severity,
                                   symbol: item.status == .notFound ? "minus.circle" : nil).fixedSize()
                    Image(systemName: open ? "chevron.down" : "chevron.forward").font(.caption).foregroundStyle(.secondary).frame(width: 14)
                }
                .frame(minHeight: AppTokens.minRowHeight).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(category.rawValue)，\(item.status.rawValue)")
            .accessibilityValue(open ? "已展开" : "已折叠")
            .accessibilityHint(open ? "收起检查说明" : "展开查看检查范围和结果说明")
            if open {
                Text(item.detail).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.bottom, AppTokens.rowGap).padding(.leading, 30)
            }
        }
    }
}

struct ImageMetadataCategoryDescription {
    let status: ImageMetadataReport.Status
    let symbol: String
    let detail: String
    let severity: AppSeverity

    init(_ category: ImageMetadataReport.Category, status: ImageMetadataReport.Status) {
        self.status = status
        let fields: String
        switch category {
        case .location:
            symbol = "location"
            fields = "GPS 经纬度、海拔、目的地坐标、区域信息，以及 IPTC 中的地点、城市和国家或地区等。"
        case .dateTime:
            symbol = "calendar"
            fields = "拍摄、数字化、创建或修改时间，以及 GPS 日期和时间。仅检查图片内的记录。"
        case .device:
            symbol = "camera"
            fields = "相机和镜头的厂商、型号、序列号，以及主机名称等。"
        case .author:
            symbol = "person.crop.circle"
            fields = "作者及作者联系方式、相机所有者、署名、版权声明、供稿人和编辑等。联系地址不代表拍摄地点。"
        case .description:
            symbol = "text.alignleft"
            fields = "图片说明、标题、文档名称、用户注释、关键词和对象名称等。"
        }
        switch status {
        case .found:
            severity = .warning
            detail = "检查\(fields)至少一个字段包含信息。"
        case .notFound:
            severity = .neutral
            detail = "检查\(fields)在上述常见字段中未发现记录。"
        case .unknown:
            severity = .unknown
            detail = "检查\(fields)部分字段为空或格式无法判读。"
        }
    }
}
