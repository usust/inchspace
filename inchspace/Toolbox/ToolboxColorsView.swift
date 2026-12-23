import SwiftUI

struct ToolboxColorsView: View {
    let model: ToolboxColors
    let copied: (ToolboxColors.Side, ToolboxColors.Format) -> Bool
    let copy: (String, ToolboxColors.Side, ToolboxColors.Format) -> Void

    var body: some View {
        let foreground = model.foreground.color, background = model.background.color
        ScrollView {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                HStack {
                    Text("输入 #RGB 或 #RRGGBB，或点击色块选择不透明的 sRGB 颜色。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: AppTokens.inlineGap)
                    Button("交换配色", systemImage: "arrow.left.arrow.right", action: model.swap)
                        .fixedSize().disabled(foreground == nil || background == nil)
                }
                HStack(alignment: .top, spacing: AppTokens.rowGap) {
                    editor(.foreground)
                    editor(.background)
                }
                if let foreground, let background {
                    sample(foreground, background)
                    results(ToolboxContrast(foreground, background))
                } else {
                    Label("两种颜色都有效时显示文字示例和对比度。", systemImage: "paintpalette")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 86)
                }
            }
            .padding(2).frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
        }
        .onDisappear { model.detach() }
    }

    private func editor(_ side: ToolboxColors.Side) -> some View {
        let draft = model.draft(side), id = model.editorID
        let rgb = draft.color
        return AppCard {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                Text(side.rawValue).font(.headline).accessibilityAddTraits(.isHeader)
                HStack(spacing: AppTokens.inlineGap) {
                    TextField("\(side.rawValue) HEX", text: model.textBinding(for: side), prompt: Text("#RRGGBB"))
                        .textFieldStyle(.roundedBorder).font(.body.monospaced()).labelsHidden()
                        .accessibilityLabel("\(side.rawValue) HEX")
                    ToolboxColorWell(color: rgb, label: side.rawValue) { color in
                        model.pick(color, for: side, editor: id)
                    }
                    .frame(width: 46, height: 26).help("选择\(side.rawValue)")
                    .overlay {
                        if rgb == nil {
                            Image(systemName: "eyedropper").frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(AppTokens.surfaceCard, in: RoundedRectangle(cornerRadius: 6))
                                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(AppTokens.separator) }
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                }.id(id)
                if let rgb {
                    valueRow(rgb.hex, for: side, as: .hex, editor: id)
                    valueRow(rgb.css, for: side, as: .rgb, editor: id)
                } else {
                    let empty = draft.text.isEmpty && draft.error == nil
                    Label(draft.hint, systemImage: empty ? "info.circle" : "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(empty ? Color.secondary : AppSeverity.error.color)
                        .accessibilityLabel("\(side.rawValue)，\(draft.hint)")
                        .fixedSize(horizontal: false, vertical: true).frame(minHeight: 52, alignment: .topLeading)
                }
            }
        }
    }

    private func valueRow(_ value: String, for side: ToolboxColors.Side, as format: ToolboxColors.Format, editor: UUID) -> some View {
        let success = copied(side, format)
        let title = (success ? "已复制" : "复制") + side.rawValue + " " + format.rawValue
        return HStack(spacing: 4) {
            Text(verbatim: value).font(.callout.monospaced()).textSelection(.enabled)
            Spacer(minLength: 0)
            Button(title, systemImage: success ? "checkmark" : "doc.on.doc") {
                guard model.copyValue(for: side, format: format, editor: editor) == value else { return }
                copy(value, side, format)
            }.labelStyle(.iconOnly).buttonStyle(.borderless).help(title).accessibilityLabel(title)
        }.frame(minHeight: 22)
    }

    private func sample(_ foreground: ToolboxRGB, _ background: ToolboxRGB) -> some View {
        let shape = RoundedRectangle(cornerRadius: AppTokens.radiusCard)
        return VStack(spacing: 6) {
            Text("文字示例 · Aa 123").font(.system(size: 24, weight: .semibold))
            Text("用前景色和背景色预览正文。The quick brown fox.").font(.system(size: 13))
        }
        .multilineTextAlignment(.center).foregroundStyle(foreground.color)
        .padding(AppTokens.cardPadding).frame(maxWidth: .infinity)
        .background(background.color, in: shape)
        .overlay { shape.strokeBorder(AppTokens.separator) }
        .accessibilityElement(children: .ignore).accessibilityLabel("文字示例，前景色 \(foreground.hex)，背景色 \(background.hex)")
    }

    private func results(_ contrast: ToolboxContrast) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                HStack {
                    Text("文字对比度").font(.headline)
                    Text("WCAG 2.2").foregroundStyle(.secondary).font(.callout)
                    Spacer()
                    Text(verbatim: contrast.displayRatio).font(AppTokens.pageTitle.monospacedDigit())
                        .accessibilityLabel(contrast.displayRatio.replacingOccurrences(of: "< ", with: "小于").replacingOccurrences(of: ":", with: " 比 "))
                }.accessibilityElement(children: .combine)
                Divider()
                ForEach(ToolboxContrast.Size.allCases, id: \.self) { size in
                    HStack {
                        Text(size.rawValue).fontWeight(.medium).frame(width: 82, alignment: .leading)
                        verdict("AA", threshold: size.aa, contrast: contrast)
                        verdict("AAA", threshold: size.aaa, contrast: contrast)
                    }.accessibilityElement(children: .combine)
                }
                Text("大字指至少 18 pt 的文字或至少 14 pt 的粗体文字。按未舍入的比值判断。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func verdict(_ name: String, threshold: Double, contrast: ToolboxContrast) -> some View {
        let passes = contrast.meets(threshold)
        let requirement = String(format: "%g", threshold)
        return HStack(spacing: 5) {
            Image(systemName: passes ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(passes ? AppSeverity.success.color : AppSeverity.error.color).accessibilityHidden(true)
            Text("\(name) \(passes ? "通过" : "未通过")")
            Text(verbatim: "≥ \(requirement):1").foregroundStyle(.secondary)
        }.font(.callout).frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Retire the old color panel target before swapping drafts, navigating or disabling the tool.
struct ToolboxColorWell: NSViewRepresentable {
    let color: ToolboxRGB?
    let label: String
    let change: (NSColor) -> Void

    final class Well: NSColorWell {
        var hasValue = false

        // The system's Shift-click normally links wells. Each side must be editable in isolation.
        override func activate(_ exclusive: Bool) { super.activate(true) }

        override func mouseDown(with event: NSEvent) {
            guard isEnabled else { return }
            if hasValue { super.mouseDown(with: event) }
            else { activate(true) } // An empty picker must not start a drag of the last color.
        }
    }

    func makeNSView(context: Context) -> Well {
        let well = Well()
        well.supportsAlpha = false
        well.target = context.coordinator
        well.action = #selector(Coordinator.changed(_:))
        return well
    }

    func updateNSView(_ well: Well, context: Context) {
        context.coordinator.change = change
        well.isEnabled = context.environment.isEnabled
        well.setAccessibilityLabel("选择\(label)")
        well.setAccessibilityValue(color?.hex ?? "未设定")
        let invalidated = well.hasValue && color == nil
        if well.isActive && (!well.isEnabled || invalidated) { well.deactivate() }
        well.hasValue = color != nil
        if let color, color != ToolboxRGB(color: well.color) { well.color = NSColor(color.color) }
        if invalidated { well.color = .white }
    }

    static func dismantleNSView(_ well: Well, coordinator: Coordinator) {
        well.target = nil
        well.action = nil
        if well.isActive { well.deactivate() }
    }

    func makeCoordinator() -> Coordinator { Coordinator(change) }

    final class Coordinator: NSObject {
        var change: (NSColor) -> Void
        init(_ change: @escaping (NSColor) -> Void) { self.change = change }
        @objc func changed(_ well: NSColorWell) { if well.isEnabled { change(well.color) } }
    }
}
