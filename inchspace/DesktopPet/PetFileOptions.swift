import Combine
import SwiftUI

nonisolated enum PetClipboardType: String, CaseIterable, Sendable {
    case english = "英文", website = "网址", address = "IP 地址", path = "本地路径", json = "JSON"
    case timestamp = "时间戳", base64 = "Base64", color = "颜色值", image = "图片", tracking = "快递单号"
}

nonisolated enum PetDropAction: String, CaseIterable, Sendable {
    case compress = "压缩图片", convert = "转换图片格式", ocr = "提取图片文字", translateImage = "图片翻译"
    case compressBatch = "批量压缩", imagesPDF = "图片合并为 PDF"
    case compressPDF = "压缩 PDF", splitPDF = "拆分 PDF", mergePDF = "合并 PDF", extractPDF = "提取 PDF 文字"
    case unzip = "解压", browseZIP = "查看 ZIP 内容", cleanZIP = "清理 ZIP 隐藏文件"
    case terminal = "打开终端", archive = "自动归档", sync = "创建同步任务"
    case textTranslation = "文本文件翻译", summarize = "总结文本文件", textFormat = "格式化文本文件"
    case videoCompress = "压缩视频", audio = "提取音频", videoConvert = "转换视频格式"
    case language = "修改应用语言", inspect = "检查启动问题"
    case bookmark = "收藏网页", qrCode = "生成网页二维码", translate = "翻译文字", read = "朗读文字", draft = "写入 AI 草稿"
    case rename = "批量改名", package = "打包 ZIP", organize = "分类整理", reveal = "在访达中显示"

    static let groups: [(String, [Self])] = [
        ("图片", [.compress, .convert, .ocr, .translateImage, .compressBatch, .imagesPDF]),
        ("PDF", [.compressPDF, .splitPDF, .mergePDF, .extractPDF]),
        ("ZIP", [.unzip, .browseZIP, .cleanZIP]), ("文件夹", [.terminal, .archive, .sync]),
        ("文本文件", [.textTranslation, .summarize, .textFormat]), ("视频", [.videoCompress, .audio, .videoConvert]),
        ("应用", [.language, .inspect]), ("网页与文字", [.bookmark, .qrCode, .translate, .read, .draft]),
        ("通用与批量", [.rename, .package, .organize, .reveal])
    ]
}

extension PetAlertSink {
    func allows(_ type: PetClipboardType) -> Bool { !defaults.bool(forKey: "desktopPet.clipboard.skip.\(type)") }
    func allows(_ action: PetDropAction) -> Bool { !defaults.bool(forKey: "desktopPet.drop.skip.\(action)") }
    func setAllowed(_ type: PetClipboardType, _ value: Bool) {
        defaults.set(!value, forKey: "desktopPet.clipboard.skip.\(type)")
        restart(.clipboard)
    }
    func setAllowed(_ action: PetDropAction, _ value: Bool) {
        defaults.set(!value, forKey: "desktopPet.drop.skip.\(action)")
        objectWillChange.send()
        invalidate(.drop)
    }
    var acceptsDrops: Bool { isEnabled(.drop) && !quiet && PetDropAction.allCases.contains(where: allows) }
}

struct PetClipboardOptions: View {
    let sink: PetAlertSink
    @State private var enabled: Set<PetClipboardType>

    init(sink: PetAlertSink) {
        self.sink = sink
        _enabled = State(initialValue: Set(PetClipboardType.allCases.filter(sink.allows)))
    }

    var body: some View {
        DisclosureGroup("识别内容（\(enabled.count) / \(PetClipboardType.allCases.count)）") {
            PetOptionGrid(items: PetClipboardType.allCases, enabled: $enabled, change: sink.setAllowed)
        }.font(.callout)
    }
}

struct PetDropOptions: View {
    let sink: PetAlertSink
    @State private var enabled: Set<PetDropAction>

    init(sink: PetAlertSink) {
        self.sink = sink
        _enabled = State(initialValue: Set(PetDropAction.allCases.filter(sink.allows)))
    }

    var body: some View {
        DisclosureGroup("拖放操作（\(enabled.count) / \(PetDropAction.allCases.count)）") {
            ForEach(PetDropAction.groups.indices, id: \.self) { index in
                let group = PetDropAction.groups[index]
                VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    Text(group.0).fontWeight(.medium)
                    PetOptionGrid(items: group.1, enabled: $enabled, change: sink.setAllowed)
                }
            }
            Text("AI 操作只填入草稿。改名、移动文件前会显示预览。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }.font(.callout)
    }
}

private struct PetOptionGrid<T: Hashable & RawRepresentable>: View where T.RawValue == String {
    let items: [T]
    @Binding var enabled: Set<T>
    let change: (T, Bool) -> Void

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 145), alignment: .leading)], alignment: .leading) {
            ForEach(items, id: \.self) { item in
                Toggle(item.rawValue, isOn: Binding(get: { enabled.contains(item) }, set: { value in
                    if value { enabled.insert(item) } else { enabled.remove(item) }
                    change(item, value)
                })).toggleStyle(.checkbox)
            }
        }.padding(.vertical, 4)
    }
}

extension PetAlertKind {
    var folderLimit: (range: ClosedRange<Int>, step: Int, initial: Int, unit: String) {
        switch self {
        case .largeDownloads: (10...100_000, 10, 500, "MB")
        case .screenshotClutter: (5...500, 5, 20, "张")
        case .desktopClutter: (5...500, 5, 30, "个文件")
        default: (5...1_000, 5, 50, "个文件")
        }
    }
}

extension PetAlertSink {
    func limit(_ kind: PetAlertKind) -> Int {
        let value = defaults.integer(forKey: "desktopPet.folderLimit.\(kind.rawValue)")
        return kind.folderLimit.range.contains(value) ? value : kind.folderLimit.initial
    }

    func setLimit(_ value: Int, for kind: PetAlertKind) {
        guard kind.folderLimit.range.contains(value) else { return }
        defaults.set(value, forKey: "desktopPet.folderLimit.\(kind.rawValue)")
        restart(kind)
    }
}

struct PetFolderLimitOptions: View {
    let kind: PetAlertKind
    let sink: PetAlertSink
    @State private var value: Int

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        self.sink = sink
        _value = State(initialValue: sink.limit(kind))
    }

    var body: some View {
        let options = kind.folderLimit
        Stepper("达到 \(value) \(options.unit)时提醒", value: $value, in: options.range, step: options.step)
            .font(.callout).monospacedDigit().fixedSize()
            .onChange(of: value) { _, next in sink.setLimit(next, for: kind) }
    }
}
