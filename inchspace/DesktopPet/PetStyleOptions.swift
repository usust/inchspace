import SwiftUI
import UniformTypeIdentifiers

struct PetStyleOptions: View {
    let kind: PetAlertKind
    @ObservedObject private var style: PetStyleStore
    @State private var choosingFavorites = false
    @State private var choosingCity = false
    @State private var importing = false
    @State private var removing: PetCustomRecord?
    @State private var error: String?

    init(kind: PetAlertKind, sink: PetAlertSink) {
        self.kind = kind
        style = sink.style
    }

    @ViewBuilder var body: some View {
        switch kind {
        case .nickname:
            TextField("昵称，最多 20 个字", text: Binding(get: { style.nickname }, set: { value in
                style.nickname = String(value.filter { !$0.isNewline && $0 != "\t" }.prefix(20))
            })).textFieldStyle(.roundedBorder).frame(maxWidth: 215).accessibilityLabel("宠物昵称")
        case .personality:
            Picker("性格", selection: $style.personality) {
                ForEach(PetPersonality.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden().frame(maxWidth: 264)
        case .birthday: birthday
        case .weatherRain, .weatherSun: weather
        case .dailyPet: daily
        case .customPet: custom
        default: EmptyView()
        }
    }

    @ViewBuilder private var birthday: some View {
        if let day = style.birthday {
            HStack {
                Picker("月", selection: Binding(get: { day.month }, set: { month in
                    style.birthday = PetBirthday(month: month, day: min(day.day, PetBirthday.days(in: month)))
                })) {
                    ForEach(1...12, id: \.self) { Text("\($0) 月").tag($0) }
                }.labelsHidden().fixedSize()
                Picker("日", selection: Binding(get: { day.day }, set: { style.birthday = PetBirthday(month: day.month, day: $0) })) {
                    ForEach(1...PetBirthday.days(in: day.month), id: \.self) { Text("\($0) 日").tag($0) }
                }.labelsHidden().fixedSize()
                Button("清除") { style.birthday = nil }.buttonStyle(.link)
            }
        } else {
            HStack {
                Button("设置生日") {
                    let date = Calendar(identifier: .gregorian).dateComponents([.month, .day], from: Date())
                    style.birthday = PetBirthday(month: date.month ?? 1, day: date.day ?? 1)
                }.buttonStyle(.link)
                Text("仅在本机保存月和日").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var daily: some View {
        HStack {
            Text("今日 · \(style.daily(on: style.today).title)")
            Button(style.favorites.isEmpty ? "选择收藏…" : "收藏 \(style.favorites.count) 只…") {
                choosingFavorites = true
            }.buttonStyle(.link)
        }
        .font(.callout)
        .sheet(isPresented: $choosingFavorites) { PetFavoritePicker(style: style) }
    }

    private var weather: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if let place = style.place {
                    Text(place.name).lineLimit(1).help(place.name)
                    Button("更改…") { choosingCity = true }.buttonStyle(.link)
                    Button("清除") { style.setPlace(nil) }.buttonStyle(.link)
                } else {
                    Button("选择城市…") { choosingCity = true }.buttonStyle(.link)
                }
            }
            if let warning = style.weatherIssue {
                HStack {
                    Text(warning).foregroundStyle(.orange)
                    Button("重试") { style.updateWeather() }.buttonStyle(.link)
                }
            } else if let date = style.checkedAt {
                let status = style.sky == .sun ? "晴天" : style.sky == .rain ? "有雨" : "暂无天气装饰"
                Text("\(status) · \(date.formatted(date: .omitted, time: .shortened)) 更新").foregroundStyle(.secondary)
            }
            Text("联网获取所选城市的天气，无需定位。雨伞和太阳镜共用城市。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Link("天气数据由 Open-Meteo 提供", destination: URL(string: "https://open-meteo.com/")!)
        }
        .font(.callout)
        .sheet(isPresented: $choosingCity) { PetCityPicker(style: style) }
    }

    private var custom: some View {
        VStack(alignment: .leading, spacing: 5) {
            if !style.records.isEmpty {
                HStack {
                    if let image = style.custom?.frame(0) {
                        Image(decorative: image, scale: 1).resizable().scaledToFit().frame(width: 38, height: 42)
                    }
                    Picker("自定义角色", selection: Binding(get: { style.selected }, set: { style.select($0) })) {
                        ForEach(style.records) { record in
                            Text(record.title).tag(Optional(record.id))
                        }
                    }.labelsHidden().frame(maxWidth: 180)
                    Button("移除…") { removing = style.records.first { $0.id == style.selected } }.buttonStyle(.link)
                }
                Text("优先显示自定义角色。关闭后恢复内置角色或每日随机。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let issue = style.customIssue { Text(issue).foregroundStyle(.orange) }
            Button(importing ? "正在导入…" : "导入图片或图集…", action: chooseImage)
                .disabled(importing).buttonStyle(.link)
            Text("请选择有权使用的 PNG 或 WebP。支持透明单图、960×416 和 Codex 图集。960×624 和 768×832 图集还支持坐下、趴下和睡觉。")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
        .onAppear { style.loadSelection() }
        .alert("移除自定义角色？", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { record in
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                do { try style.remove(record) } catch { self.error = error.localizedDescription }
            }
        } message: { record in
            Text("仅移除寸空间中「\(record.title)」的本机副本，保留原图。")
        }
        .alert("角色操作未完成", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了", role: .cancel) {}
        } message: { Text(error ?? "") }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .webP]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "导入"
        panel.message = "支持 16 MB 以内的单图、5×2、5×3、4×4 和 Codex 图集。前十帧为待机和招手，接着依次为半蹲、坐下、坐着闭眼、趴下、睡觉。4×4 图集最后一格为前倾撑地。"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            importing = true
            Task {
                defer { importing = false }
                do { try await style.add(url) } catch { self.error = error.localizedDescription }
            }
        }
    }
}

private struct PetFavoritePicker: View {
    @ObservedObject var style: PetStyleStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("每日随机").font(.title2.bold())
            Text("点选喜欢的角色。没有收藏时，从全部内置角色中轮换。")
                .font(.callout).foregroundStyle(.secondary)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 6), spacing: 10) {
                ForEach(PetCharacter.allCases, id: \.self) { character in
                    let chosen = style.favorites.contains(character)
                    Button {
                        if chosen { style.favorites.remove(character) } else { style.favorites.insert(character) }
                    } label: {
                        VStack(spacing: 3) {
                            PetPortrait(character: character).frame(width: 60, height: 56)
                            Text(character.title).lineLimit(1).font(.callout)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, 6)
                        .background(Color.accentColor.opacity(chosen ? 0.12 : 0.03), in: .rect(cornerRadius: 10))
                        .overlay(alignment: .topTrailing) {
                            if chosen { Image(systemName: "heart.fill").foregroundStyle(.pink).padding(5) }
                        }
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                }
            }
            HStack {
                Button("清空收藏") { style.favorites.removeAll() }.disabled(style.favorites.isEmpty)
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 564)
    }
}

private struct PetCityPicker: View {
    @ObservedObject var style: PetStyleStore
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var cities: [PetWeatherPlace] = []
    @State private var issue: String?
    @State private var search: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("选择天气城市").font(.title2.bold())
            Text("点击联网搜索后，Open-Meteo 会收到城市名。选定后，宠物在桌面时每 30 分钟用城市中心的大致坐标查询天气。不会读取设备位置。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                TextField("城市名或拼音", text: $query).textFieldStyle(.roundedBorder).disabled(search != nil)
                    .onChange(of: query) { cities.removeAll(); issue = nil }
                Button(search == nil ? "联网搜索" : "搜索中…", action: findCities).keyboardShortcut(.defaultAction)
                    .disabled(search != nil || !(2...64).contains(query.trimmingCharacters(in: .whitespacesAndNewlines).count))
            }
            List(cities) { city in
                Button {
                    style.setPlace(city)
                    dismiss()
                } label: {
                    HStack {
                        Text(city.name)
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.secondary)
                    }.padding(.vertical, 5).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            .frame(height: 180)
            .overlay {
                if search != nil { ProgressView().controlSize(.small) }
                else if let issue { Text(issue).foregroundStyle(.secondary) }
            }
            HStack {
                Link("Open-Meteo · GeoNames", destination: URL(string: "https://open-meteo.com/en/docs/geocoding-api")!)
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20).frame(width: 450)
        .onDisappear { search?.cancel() }
    }

    private func findCities() {
        issue = nil
        cities.removeAll()
        search = Task {
            defer { search = nil }
            do {
                let result = try await PetWeather.cities(for: query)
                guard !Task.isCancelled else { return }
                cities = result
                if result.isEmpty { issue = "未找到城市，试试拼音或英文名。" }
            } catch {
                if !Task.isCancelled { issue = "搜索失败，请检查网络后重试。" }
            }
        }
    }
}
