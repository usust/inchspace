import AppKit
import SwiftUI

struct QRCodeReaderView: WorkspacePage {
    @State private var model: QRCodeReaderModel
    @Environment(\.isEnabled) private var enabled
    @FocusState private var listFocused: Bool

    init(model: QRCodeReaderModel? = nil) {
        _model = State(initialValue: model ?? QRCodeReaderModel())
    }

    var pageContent: some View {
        AppPage(.browser) {
            if model.isBusy {
                ProgressView("正在本机识别二维码…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let scan = model.scan {
                GeometryReader { proxy in
                    results(scan, textHeight: QRCodePreviewLayout.textHeight(in: proxy.size.height))
                }
                .disabled(model.isChoosing)
            } else {
                introduction
            }
        }
        .appWindowToolbar(.qrCodeReader, subtitle: "仅在本机识别，不打开链接") {
            Button(model.isBusy ? "取消识别" : "清空", systemImage: "xmark.circle", action: model.clear)
                .labelStyle(.titleOnly)
                .disabled(model.isChoosing || (!model.isBusy && model.scan == nil && model.errorMessage == nil))
                .help(model.isBusy ? "停止本次识别" : "清空图片和识别结果，保留原文件和剪贴板")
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
        .background { QRCodeReaderWindow(model: model).allowsHitTesting(false) }
        .onChange(of: enabled) { _, value in if !value { model.hide() } }
        .onDisappear { model.leave() }
    }

    private var introduction: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.cardPadding) {
                if let error = model.errorMessage { AppBanner(error, severity: .error) }
                AppSection("从图片读取二维码") {
                    AppCard {
                        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                            Label("选择一张本机 PNG、JPEG 或单帧 HEIC 图片。最多识别 256 个二维码。", systemImage: "photo")
                            Label("图片不超过 64 MiB、2400 万像素，每边最多 16000 像素。长边超过 4096 像素时会缩小后识别。", systemImage: "crop")
                            Label("预览会显示原图中的信息。识别文字默认隐藏，可按编号查看或复制。", systemImage: "eye.slash")
                            Label("不读取剪贴板，不上传图片。离开本页会清空图片和识别结果。", systemImage: "lock")
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(AppTokens.compactMargin).frame(maxWidth: AppTokens.formWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
    }

    private func results(_ scan: QRCodeScan, textHeight: CGFloat) -> some View {
        VStack(spacing: AppTokens.rowGap) {
            HStack(spacing: AppTokens.rowGap) {
                QRCodePreview(scan: scan, selected: model.selectedID) { id in
                    model.select(id)
                    listFocused = true
                }
                if !scan.codes.isEmpty { codeList(scan.codes) }
            }
            if scan.codes.isEmpty {
                Label("未识别到二维码，请尝试裁剪图片或选择更清晰的图片。", systemImage: "qrcode.viewfinder")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if let code = model.selected {
                detail(code, height: textHeight)
            }
        }
        .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.rowGap)
        .textSelection(.disabled).privacySensitive()
    }

    private func codeList(_ codes: [QRCodeDetection]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("二维码 · \(codes.count) 个").font(.headline).accessibilityAddTraits(.isHeader)
                .padding(AppTokens.rowGap)
            Divider()
            codeTable(codes)
        }
        .frame(width: 176).clipShape(.rect(cornerRadius: AppTokens.radiusCard)).appSurface()
    }

    private func codeTable(_ codes: [QRCodeDetection]) -> some View {
        ScrollViewReader { proxy in
            Table(codes, selection: Binding(get: { model.selectedID }, set: { id in
                if let id { model.select(id) }
            })) {
                TableColumn("编号和位置") { code in
                    let position = QRCodePreviewLayout.position(code.bounds)
                    HStack {
                        Text("\(code.id)").font(.body.monospacedDigit().weight(.semibold))
                            .frame(minWidth: 30, alignment: .leading)
                        Text(position)
                        Spacer(minLength: 0)
                        if code.id == model.selectedID { Image(systemName: "checkmark") }
                    }
                    .frame(minHeight: 32).contentShape(Rectangle())
                    .accessibilityElement(children: .ignore).accessibilityLabel("二维码 \(code.id)，\(position)")
                }
            }
            .tableColumnHeaders(.hidden).environment(\.defaultMinListRowHeight, 40)
            .appTable().focused($listFocused)
            .accessibilityLabel("按编号选择二维码")
            .onAppear { listFocused = true }
            .onChange(of: model.selectedID) { _, id in if let id { proxy.scrollTo(id) } }
        }
    }

    private func detail(_ code: QRCodeDetection, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(spacing: AppTokens.inlineGap) {
                Text("二维码 \(code.id)").font(.headline).monospacedDigit().accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                if model.isRevealed {
                    Button("隐藏内容", systemImage: "eye.slash", action: model.hide)
                        .keyboardShortcut(.cancelAction).help("隐藏识别内容（Esc）")
                } else {
                    Button("查看内容", systemImage: "eye", action: model.toggleReveal)
                        .help("仅显示所选二维码的文字，不打开链接")
                }
                Button("复制文字", systemImage: "doc.on.doc", action: model.copyText)
                    .buttonStyle(WorkspacePrimaryButtonStyle())
                    .help("将系统识别出的文字复制到剪贴板，保留识别结果中的空格、换行和控制字符")
            }
            .buttonStyle(WorkspaceOutlineButtonStyle()).disabled(!model.canCopy)
            Group {
                if let text = model.displayText {
                    ScrollView {
                        Text(verbatim: text).font(.body.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }.id(code.id)
                } else {
                    Label(model.canCopy ? "内容已隐藏，可直接复制文字。" : "未读到可复制的文字。",
                          systemImage: model.canCopy ? "eye.slash" : "text.badge.xmark")
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: height)
            .padding(AppTokens.rowGap).appSurface()
            Text(model.copyMessage ?? (model.isRevealed
                 ? "以系统识别结果为准。控制字符会转义显示，复制时保留识别出的文字。"
                 : "以系统识别结果为准。切换二维码或窗口失焦时隐藏文字。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .onChange(of: model.copyMessage) { _, message in
                    if let message { AccessibilityNotification.Announcement(message).post() }
                }
        }
    }
}

enum QRCodePreviewLayout {
    // Split the space gained above the compact window between the image and the text.
    static func textHeight(in height: CGFloat) -> CGFloat {
        max(56, min(300, (height - 296) / 2))
    }

    static func position(_ bounds: CGRect) -> String {
        let x = bounds.midX < 1 / 3.0 ? 0 : bounds.midX < 2 / 3.0 ? 1 : 2
        let y = bounds.midY < 1 / 3.0 ? 0 : bounds.midY < 2 / 3.0 ? 1 : 2
        return ["左上方", "上方", "右上方", "左侧", "中央", "右侧", "左下方", "下方", "右下方"][y * 3 + x]
    }

    static func frame(_ bounds: CGRect, in size: CGSize) -> CGRect {
        CGRect(x: bounds.minX * size.width, y: bounds.minY * size.height,
               width: bounds.width * size.width, height: bounds.height * size.height)
    }
}

private struct QRCodePreview: View {
    let scan: QRCodeScan
    let selected: Int?
    let select: (Int) -> Void

    var body: some View {
        Image(decorative: scan.image, scale: 1)
            .resizable().scaledToFit()
            // The overlay follows the fitted image, excluding any letterboxing.
            .overlay {
                GeometryReader { image in
                    ForEach(scan.codes, id: \.id) { code in
                        let rect = QRCodePreviewLayout.frame(code.bounds, in: image.size)
                        let active = code.id == selected
                        Button { select(code.id) } label: {
                            Rectangle().fill(active ? Color.accentColor.opacity(0.18) : Color.clear)
                                .overlay { Rectangle().stroke(.white, lineWidth: active ? 6 : 3) }
                                .overlay { Rectangle().stroke(active ? Color.accentColor : .black, lineWidth: active ? 4 : 1) }
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).focusable(false)
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY).zIndex(active ? 1 : 0)
                        if active || min(rect.width, rect.height) >= 36 {
                            Text("\(code.id)").font(.callout.monospacedDigit().bold()).foregroundStyle(.white)
                                .padding(.horizontal, 4).frame(minWidth: 20, minHeight: 20)
                                .background(active ? Color.accentColor : .black, in: .capsule)
                                .position(x: min(rect.minX + 16, image.size.width - 16),
                                          y: min(rect.minY + 10, image.size.height - 10))
                                .allowsHitTesting(false).zIndex(active ? 2 : 0)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(AppTokens.rowGap).appSurface().accessibilityHidden(true)
    }
}

private struct QRCodeReaderWindow: NSViewRepresentable {
    let model: QRCodeReaderModel

    func makeNSView(context: Context) -> Observer {
        let view = Observer()
        for name in [NSWindow.didResignKeyNotification, NSWindow.willMiniaturizeNotification,
                     NSWindow.willCloseNotification, NSApplication.willResignActiveNotification,
                     NSApplication.willHideNotification] {
            NotificationCenter.default.addObserver(view, selector: #selector(Observer.changed(_:)), name: name, object: nil)
        }
        return view
    }

    func updateNSView(_ view: Observer, context: Context) { view.model = model }

    final class Observer: NSView {
        weak var model: QRCodeReaderModel?

        @objc func changed(_ notification: Notification) {
            guard let window else { return }
            if let sender = notification.object as? NSWindow, sender !== window { return }
            if notification.name == NSWindow.willCloseNotification { model?.leave() }
            else { model?.hide() }
        }
    }
}
