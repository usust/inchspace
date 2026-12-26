import Foundation

extension AIChatPreferenceFields {
    static func petFields(_ pet: DesktopPetController) -> [AIConfigField] {
        let sink = pet.alerts
        let style = sink.style
        let defaults = PetPreferences()
        let roles = PetCharacter.allCases.map { "\($0.title)=\($0.rawValue)" }.joined(separator: "、")
        func option(_ key: String, _ title: String, _ path: WritableKeyPath<PetPreferences, Bool>,
                    risk: String? = nil) -> AIConfigField {
            flag("pet.\(key)", "桌宠\(title)", defaults[keyPath: path], risk: risk,
                 get: { sink.options[keyPath: path] }, set: { sink.options[keyPath: path] = $0 })
        }
        func gesture(_ key: String, _ title: String, _ path: WritableKeyPath<PetPreferences, PetShortcut>) -> AIConfigField {
            choice("pet.\(key)", "桌宠\(title)动作", defaults[keyPath: path], PetShortcut.gestures,
                   get: { sink.options[keyPath: path] }, set: { action in
                guard sink.available(action) else { throw AIChatToolError.unavailable }
                sink.options[keyPath: path] = action
            })
        }
        var fields: [AIConfigField] = [
            integer("pet.bubbleSeconds", "桌宠气泡停留秒数", 8, 3...60,
                    get: { sink.seconds }, set: { sink.seconds = $0 }),
            choice("pet.size", "桌宠大小", .medium, PetSize.allCases,
                   get: { pet.size }, set: { pet.size = $0 }),
            flag("pet.enabled", "将桌面宠物放到桌面", false,
                 risk: "显示宠物会恢复已开启的监视和联网提醒，收起会停止当前计时和监视。",
                 get: { pet.isEnabled }, set: pet.setEnabled),
            flag("pet.showsAudio", "桌宠显示耳机与音箱装饰", true,
                 get: { pet.showsAudio }, set: { pet.showsAudio = $0 }),
            choice("pet.character", "桌宠基础角色（每日随机或自定义启用时优先显示其角色。\(roles)）", .maltese,
                   PetCharacter.allCases, get: { pet.character }, set: { pet.character = $0 }),
            choice("pet.posture", "桌宠姿势（角色支持时生效）", .automatic, PetPosture.allCases,
                   get: { style.posture }, set: { style.posture = $0 }),
            choice("pet.personality", "桌宠性格", .lively, PetPersonality.allCases,
                   get: { style.personality }, set: { style.personality = $0 }),
            text("pet.nickname", "桌宠昵称", "", 20, get: { style.nickname }, set: { style.nickname = $0 }),
            text("pet.birthday", "桌宠生日装扮日期，MM-DD 或空值清除", "", 5,
                 valid: { $0.isEmpty || birthday($0) != nil }, get: {
                     guard let day = style.birthday else { return "" }
                     return String(format: "%02d-%02d", day.month, day.day)
                 }, set: { style.birthday = birthday($0) }),
            option("prioritize", "优先显示重要提醒", \.prioritize),
            option("mergeDownloads", "合并下载提醒", \.merge),
            option("mergeScreenshots", "合并截图提醒", \.mergeScreenshots),
            option("mergeMail", "按账户合并同时到达的邮件", \.mergeMail),
            option("keepMissed", "标记错过的提醒", \.keepMissed, risk: "关闭会清空已错过的提醒。"),
            option("privateMode", "隐私模式只显示图标", \.privateMode, risk: "关闭隐私模式后气泡可能显示邮件和其他提醒详情。"),
            option("importantOnly", "专注时仅显示重要提醒", \.importantOnly),
            option("drag", "允许拖动调整位置", \.drag),
            option("hoverInfo", "悬停显示设备和任务状态", \.hoverInfo),
            option("dockToWindow", "跟随前台窗口边缘", \.dockToWindow, risk: "跟随前台窗口需要 macOS 辅助功能授权。"),
            gesture("tap", "单击", \.tap), gesture("doubleTap", "双击", \.doubleTap),
            flag("petAlerts.mail", "桌宠新邮件提醒", false, risk: "开启后会请求自动化访问「邮件」并显示新邮件发件人及主题。",
                 get: { pet.mailAlerts.isEnabled }, set: pet.mailAlerts.setEnabled)
        ]
        fields += petTimeFields(sink)
        fields += petEventFields(sink)
        for item in PetShortcut.allCases where item != .none {
            fields.append(flag("petMenu.\(item)", "桌宠右键菜单显示\(item.rawValue)", defaults.menu.contains(item),
                               get: { sink.options.menu.contains(item) }, set: { enabled in
                if enabled { sink.options.menu.insert(item) } else { sink.options.menu.remove(item) }
            }))
        }
        for role in PetCharacter.allCases {
            fields.append(flag("petFavorites.\(role.rawValue)", "桌宠每日随机收藏\(role.title)", false,
                               get: { style.favorites.contains(role) }, set: { enabled in
                if enabled { style.favorites.insert(role) } else { style.favorites.remove(role) }
            }))
        }
        return fields
    }

    private static func birthday(_ text: String) -> PetBirthday? {
        guard text.wholeMatch(of: #/[0-9]{2}-[0-9]{2}/#) != nil,
              let month = Int(text.prefix(2)), let day = Int(text.suffix(2)) else { return nil }
        let value = PetBirthday(month: month, day: day)
        return value.valid ? value : nil
    }

    private static func petTimeFields(_ sink: PetAlertSink) -> [AIConfigField] {
        let defaults = PetPreferences()
        let quiet = PetQuietHours()
        func time(_ key: String, _ title: String, _ path: WritableKeyPath<PetQuietHours, Int>) -> AIConfigField {
            func format(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }
            func minute(_ value: String) -> Int? {
                guard value.wholeMatch(of: #/([01][0-9]|2[0-3]):[0-5][0-9]/#) != nil,
                      let hour = Int(value.prefix(2)), let minutes = Int(value.suffix(2)) else { return nil }
                return hour * 60 + minutes
            }
            return text("pet.\(key)", "桌宠免打扰\(title)时间（HH:mm）", format(quiet[keyPath: path]), 5,
                        privateValue: false, valid: { minute($0) != nil }, get: { format(sink.schedule[keyPath: path]) },
                        set: { string in
                guard let value = minute(string) else { throw AIChatToolError.invalidCall }
                sink.schedule[keyPath: path] = value
            })
        }
        func interval(_ key: String, _ title: String, _ path: WritableKeyPath<PetPreferences, Int>) -> AIConfigField {
            integer("pet.\(key)", "桌宠\(title)提醒间隔（分钟，步长 5）", defaults[keyPath: path], 5...180, step: 5,
                    get: { sink.options[keyPath: path] }, set: { sink.options[keyPath: path] = $0 })
        }
        return [
            flag("pet.quietHours", "桌宠定时免打扰", quiet.enabled, get: { sink.schedule.enabled }, set: { sink.schedule.enabled = $0 }),
            flag("pet.quietFullScreen", "全屏时暂停桌宠提醒", quiet.fullScreen,
                 get: { sink.schedule.fullScreen }, set: { sink.schedule.fullScreen = $0 }),
            time("quietStart", "开始", \.start), time("quietEnd", "结束", \.end),
            integer("pet.breakMinutes", "桌宠久坐提醒间隔（分钟，步长 5）", 60, 5...180, step: 5,
                    get: { sink.breakMinutes }, set: { sink.breakMinutes = $0 }),
            integer("pet.focusMinutes", "桌宠下次专注时长（分钟）", defaults.focusMinutes, 1...180,
                    get: { sink.options.focusMinutes }, set: { sink.options.focusMinutes = $0 }),
            integer("pet.restMinutes", "桌宠下次休息时长（分钟）", defaults.restMinutes, 1...60,
                    get: { sink.options.restMinutes }, set: { sink.options.restMinutes = $0 }),
            integer("pet.countdownMinutes", "桌宠倒计时分钟数（仅 5、10、30、60）", defaults.countdownMinutes, 5...60,
                    choices: [5, 10, 30, 60], get: { sink.options.countdownMinutes }, set: { sink.options.countdownMinutes = $0 }),
            interval("waterMinutes", "喝水", \.waterMinutes), interval("eyeMinutes", "护眼", \.eyeMinutes),
            interval("stretchMinutes", "伸展", \.stretchMinutes)
        ]
    }

    private static func petEventFields(_ sink: PetAlertSink) -> [AIConfigField] {
        var fields = PetAlertKind.allCases.map { kind in
            flag("petAlerts.\(kind.rawValue)", "桌宠\(kind.title)开关", false, risk: petRisk(kind),
                 get: { sink.enabled.contains(kind) }, set: { sink.setEnabled(kind, $0) })
        }
        for kind in [PetAlertKind.screenshotClutter, .desktopClutter, .downloadBacklog, .largeDownloads] {
            let limit = kind.folderLimit
            fields.append(integer("petLimits.\(kind.rawValue)", "桌宠\(kind.title)阈值（\(limit.unit)，步长 \(limit.step)）",
                                  limit.initial, limit.range, step: limit.step,
                                  risk: "更改后会调整已启用文件夹监视的触发阈值，可能增加或减少扫描结果和提醒。",
                                  get: { sink.limit(kind) }, set: { sink.setLimit($0, for: kind) }))
        }
        for item in PetClipboardType.allCases {
            fields.append(flag("petClipboard.\(item)", "桌宠允许识别剪贴板\(item.rawValue)", true,
                               risk: "变更本机剪贴板识别范围。已开启监听时会应用新范围。",
                               get: { sink.allows(item) }, set: { sink.setAllowed(item, $0) }))
        }
        for item in PetDropAction.allCases {
            fields.append(flag("petDrop.\(item)", "桌宠拖放菜单显示\(item.rawValue)", true,
                               get: { sink.allows(item) }, set: { sink.setAllowed(item, $0) }))
        }
        for kind in [PetAlertKind.docker, .githubActions] {
            let key = PetDeveloperTarget.key(kind)
            let title = kind == .docker ? "桌宠 Docker 容器名称" : "桌宠 GitHub Actions 仓库名（owner/repo）"
            fields.append(text("pet.\(kind.rawValue)Target", title, "", 255, risk: petRisk(kind),
                               valid: { $0.isEmpty || PetDeveloperTarget.named(kind, value: $0) != nil },
                               get: { sink.defaults.string(forKey: key) ?? "" }, set: { value in
                guard sink.saveDeveloperName(value, for: kind) else { throw AIChatToolError.invalidCall }
            }))
        }
        return fields
    }

    private static func petRisk(_ kind: PetAlertKind) -> String {
        if kind.clipboardSource { return "开启后会持续在本机识别新复制的剪贴板内容。" }
        if kind.petFolder != nil { return "开启后会监视对应本机文件夹，可能申请系统访问权限。" }
        switch kind {
        case .calendar, .reminders: return "开启后将读取本机\(kind.title)，可能需要 macOS 授权。"
        case .codex: return "开启后会监测本机 Codex 会话记录。"
        case .autoArchive: return "开启后会监测已授权归档工作区的文件变化。"
        case .git: return "启用后定期对已选择的本地项目运行 Git 状态检查。"
        case .githubActions: return "启用后会通过已登录的 GitHub CLI 定期联网查询该仓库。"
        case .docker: return "启用后会定期运行 Docker 客户端查询本机容器状态。"
        case .weatherRain, .weatherSun: return "启用后会将所选城市的大致坐标发送给天气服务。"
        case .focus, .countdown: return "关闭会停止正在进行的计时。"
        case .dock: return "设置为跟随窗口时需要 macOS 辅助功能授权。"
        default:
            return "开启后会监听\(kind.title)相关事件，并可能在桌宠中显示状态摘要、进度或提醒；请核对提醒来源、频率与隐私内容。"
        }
    }
}
