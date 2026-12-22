import SwiftUI

struct DesktopPetView: WorkspacePage {
    @ObservedObject var controller: DesktopPetController
    @ObservedObject private var alerts: PetAlertSink
    @ObservedObject private var style: PetStyleStore
    @State private var preview: PetOutputKind?
    @State private var category: PetCategory?
    @State private var greeting = 0
    @AppStorage("desktopPet.tab") private var tab = PetSettingsTab.alerts
    @State private var compact = false
    @State private var query = ""
    @State private var searchRequest = 0

    init(controller: DesktopPetController) {
        self.controller = controller
        alerts = controller.alerts
        style = controller.alerts.style
    }

    private var actionTitle: String { controller.isEnabled ? "收起宠物" : "放到桌面" }
    private var supportsRest: Bool { style.supportsRest(for: controller.character, kinds: alerts.enabled) }

    var pageContent: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let appearance = tab == .appearance && key.isEmpty
        let matches = PetSettingsSection.matches(key)
        VStack(spacing: 0) {
            VStack(spacing: AppTokens.inlineGap) {
                HStack(spacing: AppTokens.rowGap) {
                    if !appearance {
                        let name = style.displayName(for: controller.character, kinds: alerts.enabled)
                        Button { tab = .appearance; query = "" } label: {
                            HStack(spacing: AppTokens.inlineGap) {
                                PetSprite(character: controller.character, accessory: controller.accessory, greeting: greeting, sink: alerts)
                                    .frame(width: 40, height: 40)
                                Text(name).font(.headline).lineLimit(1)
                            }
                        }.buttonStyle(.plain).help("查看外观与声音").accessibilityLabel("\(name) · 查看外观与声音")
                        if !compact {
                            Text(controller.isEnabled ? "已放到桌面" : "已收起").font(.callout).foregroundStyle(.secondary)
                        }
                    } else { Text("外观与声音").font(AppTokens.sectionTitle) }
                    Spacer(minLength: 4)
                    LocalToolSearchField(prompt: "搜索全部设置", text: $query, focusRequest: searchRequest, onCancel: { query = "" })
                        .frame(maxWidth: compact ? 170 : 230)
                }.frame(minHeight: 44)
                if key.isEmpty {
                    Picker("桌面宠物设置", selection: $tab) {
                        ForEach(PetSettingsTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity)
                } else {
                    HStack {
                        Text("全部设置中的搜索结果").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("返回\(tab.rawValue)") { query = "" }
                    }
                }
            }
            .padding(.horizontal, AppTokens.compactMargin).padding(.vertical, AppTokens.inlineGap)
            .frame(maxWidth: AppTokens.formWidth)
            Divider()
            AppPage(.form) {
                if appearance || matches.contains(.preview) { stage }
                if appearance || matches.contains(.appearance) { appearanceCard }
                if matches.contains(.audio) { audioCard }
                if matches.contains(.credits) { credits }
                PetAlertSettings(sink: alerts, mail: controller.mailAlerts, tab: tab, query: key)
                if appearance { audioCard; credits }
            }.id(key.isEmpty ? tab.rawValue : "search")
        }
        .onGeometryChange(for: Bool.self) { $0.size.width < 590 } action: { compact = $0 }
        .appWindowToolbar(.desktopPet) {
            Button(actionTitle, systemImage: controller.isEnabled ? "eye.slash" : "pawprint.fill", action: togglePet)
                .appPrimaryToolbarAction().accessibilityIdentifier("desktopPet.toggle")
        }
        .appCommands {
            AppCommand("搜索宠物设置", key: "f") { searchRequest += 1 }
            AppCommand(actionTitle, action: togglePet)
            if controller.isEnabled { AppCommand("重置宠物位置", action: controller.resetPosition) }
        }
        .onAppear {
            controller.setPageVisible(true)
            if alerts.enabled.contains(.customPet) { style.loadSelection() }
        }
        .onDisappear { controller.setPageVisible(false) }
        .onChange(of: PetSettingsRequest.shared.query, initial: true) { _, value in
            guard let value else { return }
            query = value
            PetSettingsRequest.shared.query = nil
        }
        .onChange(of: tab) { _, _ in query = ""; preview = nil }
        .onChange(of: controller.output) { preview = nil }
        .onChange(of: controller.deviceOverride) { preview = nil }
    }

    private var appearanceCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                characterPicker
                if !supportsRest {
                    Text("所有内置宠物都能坐下、趴下和睡觉。自定义宠物需要包含休息动作的图集。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Divider()
                HStack {
                    Text("桌面大小").font(.headline)
                    Spacer()
                    Picker("桌面大小", selection: $controller.size) {
                        ForEach(PetSize.allCases, id: \.self) { size in Text(size.title).tag(size) }
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 156)
                    Button("重置位置", action: controller.resetPosition)
                        .disabled(!controller.isEnabled).help("将宠物放回主屏幕右下角")
                }
                Text("在「快捷操作」中可设置单击、双击和右键菜单。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private func togglePet() {
        preview = nil
        controller.setEnabled(!controller.isEnabled)
    }

    private var stage: some View {
        let kind = preview ?? controller.accessory
        let name = style.displayName(for: controller.character, kinds: alerts.enabled)
        return HStack(spacing: AppTokens.rowGap) {
            VStack(alignment: .leading, spacing: compact ? 6 : 10) {
                Text(name).font(.system(size: 32, weight: .bold, design: .rounded))
                    .lineLimit(1).minimumScaleFactor(0.65)
                Label(previewTitle, systemImage: kind.symbol)
                    .font(.system(size: 14, weight: .medium))
                Picker("预览装饰", selection: $preview) {
                    Text("跟随设备").tag(PetOutputKind?.none)
                    Text("试戴耳机").tag(PetOutputKind.headphones)
                    Text("预览音箱").tag(PetOutputKind.speaker)
                }
                .labelsHidden().pickerStyle(.segmented).frame(width: 218).padding(.top, compact ? 3 : 8)
                .help("仅预览装饰，不会更改桌面宠物或声音输出")
                if supportsRest {
                    VStack(alignment: .leading, spacing: 4) {
                        Picker("桌面宠物姿势", selection: $style.posture) {
                            ForEach(PetPosture.allCases, id: \.self) { posture in
                                Text(posture.title).tag(posture)
                            }
                        }
                        .labelsHidden().pickerStyle(.segmented).frame(width: 218)
                        .accessibilityIdentifier("desktopPet.posture")
                        Text("姿势同步到桌面，互动或任务结束后恢复").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Button { greeting += 1 } label: {
                PetSprite(character: controller.character, accessory: kind, greeting: greeting, sink: alerts)
                    .frame(width: compact ? 142 : 180, height: compact ? 134 : 168).contentShape(Rectangle())
            }
            .buttonStyle(.plain).help("和\(name)打招呼")
            .accessibilityLabel("和\(name)打招呼")
            .padding(.trailing, compact ? 0 : 30)
        }
        .padding(.horizontal, compact ? 18 : 32).frame(height: compact ? 170 : 202)
        .background { PetLandscape() }
        .clipShape(.rect(cornerRadius: AppTokens.radiusPanel))
    }

    private var previewTitle: String {
        if let preview { return "仅预览 · \(preview.title)" }
        if !controller.showsAudio { return "声音装饰已关闭" }
        if let custom = controller.deviceOverride { return "指定装饰 · \(custom.title)" }
        if controller.output == .unavailable { return controller.output.name }
        return "当前输出 · \(controller.output.kind.title)"
    }

    private var characterPicker: some View {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = key.isEmpty ? [] : PetCharacter.matching(key)
        let pets = matching.isEmpty ? PetCharacter.characters(in: category) : matching
        let columns = Array(repeating: GridItem(.flexible(), spacing: AppTokens.inlineGap),
                            count: min(pets.count, category == nil ? 6 : 5))
        return VStack(spacing: AppTokens.rowGap) {
            HStack {
                Text("选择宠物").font(.headline)
                Text("\(pets.count)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                Spacer()
                if matching.isEmpty {
                    Picker("宠物类别", selection: $category) {
                        Text("全部").tag(PetCategory?.none)
                        ForEach(PetCategory.allCases, id: \.self) { group in Text(group.rawValue).tag(group) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .accessibilityIdentifier("desktopPet.category")
                } else {
                    Button("查看全部宠物") { category = nil; tab = .appearance; query = "" }
                }
            }
            LazyVGrid(columns: columns, spacing: AppTokens.inlineGap) {
                ForEach(pets, id: \.self) { pet in
                    characterButton(pet)
                }
            }
        }
    }

    private func characterButton(_ pet: PetCharacter) -> some View {
        let selected = pet == controller.activeBuiltIn
        return Button {
            controller.choose(pet)
            greeting += 1
        } label: {
            VStack(spacing: 4) {
                PetPortrait(character: pet).frame(maxWidth: 80).frame(height: 70)
                Text(pet.title).font(.callout.weight(.medium)).lineLimit(1)
            }
            .padding(.vertical, 8).frame(maxWidth: .infinity)
            .background(selected ? Color.accentColor.opacity(0.09) : AppTokens.surfaceInset,
                        in: .rect(cornerRadius: AppTokens.radiusCard))
            .overlay(alignment: .topTrailing) {
                if selected {
                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.accentColor).padding(6)
                }
            }
            .overlay(RoundedRectangle(cornerRadius: AppTokens.radiusCard)
                .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.5))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(pet.details.credit)
        .accessibilityLabel(pet.title).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("desktopPet.character.\(pet.rawValue)")
    }

    private var credits: some View {
        HStack(spacing: 5) {
            if let details = controller.activeBuiltIn?.details {
                Text("宠物素材")
                if let source = details.source { Link(details.credit, destination: source) }
                else { Text(details.credit) }
                Text("· \(details.license)")
            } else if let custom = style.custom {
                Text("自定义角色 · \(custom.record.title)").lineLimit(1)
            }
            Spacer()
            if let url = Bundle.main.url(forResource: "DesktopPetLicenses", withExtension: "txt") {
                Button("素材许可") { NSWorkspace.shared.open(url) }.buttonStyle(.link)
            }
        }.font(.caption).foregroundStyle(.secondary)
    }

    private var audioCard: some View {
        AppCard {
            VStack(alignment: .leading, spacing: AppTokens.rowGap) {
                PetSettingToggle("显示耳机与音箱装饰", isOn: $controller.showsAudio)
                Divider()
                HStack(spacing: AppTokens.rowGap) {
                    AppIconTile(symbol: controller.accessory.symbol, size: 38)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统默认输出").font(.callout).foregroundStyle(.secondary)
                        if controller.showsAudio {
                            Text(controller.output.name).font(.headline).lineLimit(2).help(controller.output.name)
                        } else {
                            Text("装饰已关闭").font(.headline).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Picker("此设备的装饰", selection: $controller.deviceOverride) {
                        Text("自动识别").tag(PetOutputKind?.none)
                        Text("耳机").tag(PetOutputKind.headphones)
                        Text("音箱").tag(PetOutputKind.speaker)
                    }
                    .fixedSize().disabled(!controller.showsAudio || controller.output.uid == nil)
                    .help("只为当前输出设备记住选择，不会改变 Mac 的声音设置")
                }
                Divider()
                Text(audioHint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var audioHint: String {
        if !controller.showsAudio { return "已关闭默认设备装饰。仍可在上方试戴。" }
        if controller.output == .unavailable { return "暂时没有可用的声音输出，连接设备后会自动更新。" }
        if controller.deviceOverride != nil { return "已为这台设备记住装饰。选择「自动识别」可恢复默认。" }
        if controller.output.kind == .unknown {
            return controller.output.uid == nil ? "暂时无法识别输出类型，宠物不佩戴装饰。" : "无法判断是耳机还是扬声器。可以在上方为这台设备指定装饰。"
        }
        return "宠物跟随 Mac 的默认输出。部分播放器可以单独选择其他设备。"
    }
}

struct PetMailSettings: View {
    static let title = "新邮件提醒"
    @ObservedObject var alerts: PetMailAlerts
    let quiet: Bool

    var body: some View {
        HStack(spacing: AppTokens.rowGap) {
            AppIconTile(symbol: "envelope.badge", size: 38)
            VStack(alignment: .leading, spacing: 4) {
                Text(Self.title).font(.headline)
                Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if alerts.status == .denied,
                   let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
                    Link("打开自动化设置", destination: url).font(.callout)
                }
            }
            Spacer(minLength: 4)
            Toggle(Self.title, isOn: Binding(get: { alerts.isEnabled }, set: alerts.setEnabled))
                .labelsHidden().toggleStyle(.switch).accessibilityIdentifier("desktopPet.mailAlerts")
        }
    }

    private var hint: String {
        if quiet && alerts.isEnabled { return "免打扰中，结束后恢复新邮件提醒。" }
        return switch alerts.status {
        case .off: alerts.isEnabled ? "将宠物放到桌面后开始提醒。" : "在宠物旁显示 Mac「邮件」中的新邮件发件人和主题。首次使用需要允许自动化访问。"
        case .checking: "正在连接「邮件」，请允许寸空间控制「邮件」。"
        case .waitingForMail: "等待「邮件」App 运行。打开后，宠物会自动开始提醒。"
        case .monitoring: "正在监听 Mac「邮件」。点「知道了」或超时关闭会保持未读。"
        case .denied: "请在「隐私与安全性 → 自动化」中允许寸空间控制「邮件」。"
        case .unavailable: "暂时无法检查收件箱，宠物会自动重试。"
        }
    }
}

/// Keep the preview legible in both appearances without adding a backdrop to the desktop panel.
private struct PetLandscape: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let night = scheme == .dark
        Canvas { context, size in
            let w = size.width, h = size.height
            let sky: [Color] = night ? [Color(red: 0.15, green: 0.18, blue: 0.3), .indigo.opacity(0.6)]
                                     : [Color(red: 0.93, green: 0.96, blue: 1), Color(red: 0.68, green: 0.86, blue: 1)]
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .linearGradient(Gradient(colors: sky), startPoint: .zero, endPoint: CGPoint(x: w, y: 0)))
            context.fill(Path(ellipseIn: CGRect(x: w - 89, y: 25, width: 49, height: 49)),
                         with: .color(night ? .white.opacity(0.8) : Color(red: 1, green: 0.93, blue: 0.63)))
            for (x, y, width) in [(w - 110, 65.0, 72.0), (w - 320, 47.0, 83.0)] {
                let cloud = context.resolve(Image(systemName: "cloud.fill").renderingMode(.template))
                context.opacity = night ? 0.15 : 0.64
                context.draw(cloud, in: CGRect(x: x, y: y, width: width, height: width * 0.44))
            }
            context.opacity = 1
            for layer in 0...1 {
                let y = h - CGFloat(layer == 0 ? 92 : 47)
                let hill = Path { path in
                    path.move(to: CGPoint(x: 0, y: h))
                    path.addCurve(to: CGPoint(x: w, y: y), control1: CGPoint(x: w * 0.52, y: h + 20),
                                  control2: CGPoint(x: w * 0.64, y: y - 20))
                    path.addLine(to: CGPoint(x: w, y: h))
                    path.closeSubpath()
                }
                context.fill(hill, with: .color(layer == 0 ? .blue.opacity(0.13) : .teal.opacity(0.28)))
            }
        }.foregroundStyle(.white).accessibilityHidden(true)
    }
}
