import AppKit
import SwiftUI
import Translation

struct ScreenTranslationView: WorkspacePage {
    @ObservedObject private var controller = ScreenTranslationController.shared

    var pageContent: some View {
        AppPage(.form) {
            AppCard {
                VStack(alignment: .leading, spacing: 12) {
                    shortcut("截图快捷键", controller.shortcuts.capture.displayName, available: controller.captureKeyAvailable)
                    Divider()
                    shortcut("划词快捷键", controller.shortcuts.selection.displayName, available: controller.selectionKeyAvailable)
                    Divider()
                    if let job = controller.latest {
                        TranslationSummary(job: job, show: controller.reopen)
                    } else { LabeledContent("上次结果", value: "尚无翻译") }
                }
            }
            if !controller.captureKeyAvailable || !controller.selectionKeyAvailable {
                AppBanner("快捷键被占用，仍可打开图片或粘贴内容翻译。", severity: .warning, actionTitle: "修改快捷键") { openShortcutSettings() }
            }
            HStack {
                Button("打开图片…", systemImage: "photo", action: controller.openImage)
                    .help(controller.isCapturing ? "请先完成或取消当前截图" : "选择本机图片进行翻译")
                Button("粘贴翻译", systemImage: "clipboard", action: controller.translateClipboard)
                    .help(controller.isCapturing ? "请先完成或取消当前截图" : "翻译剪贴板里的图片或英文文字")
            }.buttonStyle(WorkspaceOutlineButtonStyle()).disabled(controller.isCapturing)
            DisclosureGroup("截图与划词帮助") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("开始截图后拖动框选英文，松开查看译文。按 Esc 取消截图。")
                    Text("选中其他应用中的英文后按划词快捷键，也可以在右键菜单中选择「服务 → 用寸空间翻译为中文」。")
                    Text("文字识别和翻译在本机完成。首次翻译时，系统可能提示下载语言包。")
                }.font(.callout).foregroundStyle(.secondary).padding(.top, 8)
            }
        }
        .appWindowToolbar(.screenTranslation, subtitle: "英语 → 简体中文") {
            if controller.isCapturing { ProgressView("请框选英文，按 Esc 取消").controlSize(.small) }
            Button("修改快捷键", systemImage: "keyboard", action: openShortcutSettings).help("查看或修改截图和划词快捷键")
            Button("开始截图", systemImage: "camera.viewfinder", action: controller.capture)
                .appPrimaryToolbarAction().disabled(controller.isCapturing)
                .help(controller.isCapturing ? "请先完成或取消当前截图" : "框选屏幕上的英文")
                .accessibilityLabel("开始截图翻译")
        }
        .appCommands {
            if !controller.isCapturing {
                AppCommand("开始截图", action: controller.capture)
                AppCommand("打开图片…", action: controller.openImage)
                AppCommand("粘贴翻译", action: controller.translateClipboard)
            }
        }
    }

    private func openShortcutSettings() {
        NotificationCenter.default.post(name: .inchspaceOpenSettings, object: nil, userInfo: ["tab": SettingsTab.general.rawValue])
    }

    private func shortcut(_ title: String, _ keys: String, available: Bool) -> some View {
        LabeledContent(title) {
            Text(keys).font(.system(.callout, design: .monospaced))
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(AppTokens.surfaceInset, in: .rect(cornerRadius: 6))
            AppStatusBadge(available ? "可用" : "已被占用", severity: available ? .success : .warning)
        }.accessibilityElement(children: .combine)
    }
}

private struct TranslationSummary: View {
    @ObservedObject var job: ScreenTranslationJob
    let show: () -> Void
    var body: some View {
        LabeledContent("上次结果") {
            switch job.phase {
            case .recognizing: AppStatusBadge("正在识别", severity: .inProgress)
            case .translating: AppStatusBadge("正在翻译", severity: .inProgress)
            case .failed: AppStatusBadge("翻译失败", severity: .error)
            case .ready: AppStatusBadge("已翻译 \(job.blocks.count) 段", severity: .success)
            }
            Button("查看结果", action: show).buttonStyle(WorkspaceOutlineButtonStyle())
        }
    }
}

struct ScreenTranslationResultView: View {
    private enum Display { case text, overlay, original }
    @ObservedObject var job: ScreenTranslationJob
    @State private var display: Display
    @State private var copied = false

    init(job: ScreenTranslationJob) {
        self.job = job
        _display = State(initialValue: job.image == nil ? .text : .overlay)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                OverviewToolIcon(.screenTranslation, size: 26)
                Text("英语 → 简体中文").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if job.phase == .ready {
                    Button(copied ? "已复制" : "复制译文", systemImage: copied ? "checkmark" : "doc.on.doc") {
                        let pasteboard = NSPasteboard.general
                        pasteboard.clearContents()
                        copied = pasteboard.setString(job.translatedText, forType: .string)
                    }.buttonStyle(WorkspaceOutlineButtonStyle())
                }
            }
            Divider()
            switch job.phase {
            case .recognizing: progress("正在识别英文…")
            case .translating: progress("正在翻译，请按系统提示准备语言包…")
            case .failed(let message):
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Label("暂时无法翻译", systemImage: "exclamationmark.circle").font(.headline)
                        Text(message).textSelection(.enabled)
                        if let settings = job.permissionSettings { Link("打开权限设置…", destination: settings) }
                        if !job.blocks.isEmpty {
                            Button("重新翻译", action: job.retry).buttonStyle(.borderedProminent)
                            Divider()
                            Text(job.blocks.map(\.source).joined(separator: "\n\n"))
                                .foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            case .ready:
                if job.image != nil {
                    Picker("显示方式", selection: $display) {
                        Text("图上译文").tag(Display.overlay)
                        Text("原图").tag(Display.original)
                        Text("双语对照").tag(Display.text)
                    }.pickerStyle(.segmented).labelsHidden()
                }
                if let image = job.image, display != .text {
                    translatedImage(image)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(job.blocks) { block in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(block.chinese ?? "").font(.title3)
                                    Text(block.source).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                    }
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { await job.recognize() }
        .onChange(of: job.phase) { _, phase in
            if phase == .ready { AccessibilityNotification.Announcement("翻译完成，共 \(job.blocks.count) 段").post() }
            if case .failed(let message) = phase { AccessibilityNotification.Announcement(message).post() }
        }
        .translationTask(job.configuration) { session in await job.translate(using: session) }
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(title) }
            .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func translatedImage(_ image: CGImage) -> some View {
        Image(decorative: image, scale: 1)
            .resizable().aspectRatio(contentMode: .fit)
            .overlay {
                if display == .overlay {
                    GeometryReader { geometry in
                        ForEach(job.blocks) { block in
                            if let bounds = block.bounds, let text = block.chinese {
                                let width = bounds.width * geometry.size.width
                                let height = bounds.height * geometry.size.height
                                Text(text)
                                    .font(.system(size: min(26, max(9, height * 0.85))))
                                    .minimumScaleFactor(0.3)
                                    .frame(width: max(1, width + 2), height: max(1, height + 2), alignment: .leading)
                                    .foregroundStyle(.black).background(.white).clipped()
                                    .position(x: bounds.midX * geometry.size.width, y: bounds.midY * geometry.size.height)
                                    .help(text)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityLabel(display == .overlay ? "译文截图" : "原始截图")
    }
}
