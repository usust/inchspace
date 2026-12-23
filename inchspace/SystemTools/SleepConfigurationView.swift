import SwiftUI
import AppKit

struct SleepConfigurationView: WorkspacePage {
    @State private var configuration = SleepConfiguration()
    @State private var current: SleepConfiguration?
    @State private var busy = false
    @State private var message: String?
    @State private var failed = false
    @State private var confirmsChanges = false
    @State private var confirmsReload = false
    private let times = [0, 1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180]

    private var changes: [String] {
        guard let current else { return [] }
        let fields = [("电池供电 · 系统睡眠", current.batterySleep, configuration.batterySleep),
                      ("电池供电 · 屏幕休眠", current.batteryDisplay, configuration.batteryDisplay),
                      ("接通电源 · 系统睡眠", current.powerSleep, configuration.powerSleep),
                      ("接通电源 · 屏幕休眠", current.powerDisplay, configuration.powerDisplay)]
        var result = fields.compactMap { label, old, new in
            old == new ? nil : "\(label)　\(timeLabel(old)) → \(timeLabel(new))"
        }
        if current.screenSaver.seconds != configuration.screenSaver.seconds {
            result.append("屏保启动时间　\(current.screenSaver.label) → \(configuration.screenSaver.label)")
        }
        return result
    }

    var pageContent: some View {
        content
        .appWindowToolbar(.sleepConfiguration, subtitle: "设置休眠和屏保启动时间") {
            if busy { ProgressView("正在处理配置").controlSize(.small) }
            Button("重新读取", systemImage: "arrow.clockwise", action: requestReload)
                .disabled(busy).help(busy ? "正在处理配置" : "读取当前休眠和屏保配置")
                .accessibilityLabel("重新读取休眠和屏保配置")
            Button("应用配置…", systemImage: "checkmark", action: { confirmsChanges = true })
                .labelStyle(.titleAndIcon).accessibilityLabel("应用休眠和屏保配置")
                .appPrimaryToolbarAction().disabled(busy || changes.isEmpty)
                .help(busy ? "正在处理配置" : changes.isEmpty ? "调整休眠或屏保时间后可应用配置" : "检查更改并应用配置")
        }
        .appCommands {
            if !busy { AppCommand("重新读取", key: "r", modifiers: .command, action: requestReload) }
            if !busy && !changes.isEmpty { AppCommand("应用配置…") { confirmsChanges = true } }
        }
        .confirmationDialog("应用以下更改？", isPresented: $confirmsChanges, titleVisibility: .visible) {
            Button("应用配置", action: apply)
            Button("取消", role: .cancel) {}
        } message: { Text(changes.joined(separator: "\n")) }
        .confirmationDialog("放弃以下更改并重新读取？", isPresented: $confirmsReload, titleVisibility: .visible) {
            Button("放弃更改并重新读取", role: .destructive, action: load)
            Button("继续编辑", role: .cancel) {}
        } message: { Text(changes.joined(separator: "\n")) }
        .preference(key: UnsavedInlineEdits.self, value: !busy && !changes.isEmpty)
        .task { if current == nil { load() } }
    }

    private var retryAction: (() -> Void)? {
        guard failed else { return nil }
        return requestReload
    }

    private func requestReload() {
        if changes.isEmpty { load() } else { confirmsReload = true }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message {
                AppBanner(message, severity: failed ? .error : .success, retry: retryAction)
                    .padding(.horizontal, 20).padding(.top, 16)
            }
            Form {
                TemporaryWakeSection(wake: .shared)
                if configuration.hasBattery {
                    Section("电池供电") {
                        timePicker("系统睡眠", value: $configuration.batterySleep)
                        timePicker("屏幕休眠", value: $configuration.batteryDisplay)
                    }
                }
                Section("接通电源") {
                    timePicker("系统睡眠", value: $configuration.powerSleep)
                    timePicker("屏幕休眠", value: $configuration.powerDisplay)
                }
                screenSaverSection
                if !changes.isEmpty {
                    Section("待应用的更改") {
                        ForEach(changes, id: \.self) { Text($0).monospacedDigit() }
                    }
                }
                Section {
                    DisclosureGroup("查看配置命令") {
                        let commands = configuration.commands(from: changes.isEmpty ? nil : current)
                        Text(commands).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("复制命令", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(commands, forType: .string)
                        }
                    }
                    .disabled(current == nil)
                } footer: { Text("更改系统睡眠或屏幕休眠时间需要管理员授权。实际休眠时间受机型与系统策略影响。") }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
    }

    private var screenSaverSection: some View {
        Section {
            if configuration.screenSaver.access == .unavailable {
                LabeledContent("闲置后启动", value: "读取失败")
            } else {
                Picker("闲置后启动", selection: $configuration.screenSaver.seconds) {
                    Text(configuration.screenSaver.defaultLabel).tag(nil as Int?)
                    let saved = [current?.screenSaver.seconds, configuration.screenSaver.seconds].compactMap { $0 }
                    ForEach(Set(times.map { $0 * 60 } + saved).sorted(), id: \.self) { seconds in
                        Text(ScreenSaverDelay.timeLabel(seconds)).tag(Optional(seconds))
                    }
                }
                .disabled(busy || current == nil || configuration.screenSaver.access == .managed)
                .accessibilityLabel("闲置后启动屏幕保护程序")
            }
        } header: {
            Text("屏幕保护程序")
        } footer: {
            switch configuration.screenSaver.access {
            case .unavailable:
                Text("无法读取屏保启动时间，请重新读取或在“系统设置 → 锁定屏幕”中检查。")
            case .managed:
                Text("屏保启动时间由管理员管理。")
            case .editable:
                if configuration.hasBattery { Text("电池供电和接通电源时共用此设置。") }
                if let warning = configuration.screenSaverWarning {
                    Label { Text(warning) } icon: { Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
            }
        }
    }

    private func timeLabel(_ value: Int) -> String { value == 0 ? "永不" : "\(value) 分钟" }

    private func timePicker(_ title: String, value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(Array(Set(times + [value.wrappedValue])).sorted(), id: \.self) { minutes in
                Text(timeLabel(minutes)).tag(minutes)
            }
        }
        .disabled(busy || current == nil)
        .help(busy ? "正在处理配置" : current == nil ? "需先读取系统配置" : title)
    }

    private func load() {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do {
                let value = try await Task.detached { try SleepConfiguration.load() }.value
                current = value
                configuration = value
                failed = false
            } catch { failed = true; message = error.localizedDescription }
        }
    }

    private func apply() {
        guard !busy, !changes.isEmpty, let previous = current else { return }
        busy = true
        message = nil
        let requested = configuration
        Task {
            defer { busy = false }
            do {
                try await Task.detached { try requested.apply(from: previous) }.value
                let value = try await Task.detached { try SleepConfiguration.load() }.value
                current = value
                configuration = value
                failed = false
                message = "配置已应用，已重新读取系统设置。"
            } catch {
                // The power changes may have succeeded before a screen saver write failed.
                if let actual = try? await Task.detached(operation: { try SleepConfiguration.load() }).value {
                    current = actual
                    configuration = actual.keepingEdits(from: previous, to: requested)
                }
                failed = true
                message = error.localizedDescription
            }
        }
    }
}

/// A process-wide, temporary wake assertion. This section deliberately has no
/// dependency on the sleep configuration draft or its loading/apply state.
struct TemporaryWakeSection: View {
    @ObservedObject var wake: TemporaryWake
    @State private var minutes = 30

    var body: some View {
        Section {
            if let session = wake.session {
                if wake.failure == .expired {
                    LabeledContent("状态", value: "已到期")
                    Button("重试释放", systemImage: "arrow.clockwise") {
                        wake.stop(session.id)
                    }
                    .help("重新释放已到期的保持唤醒请求")
                } else {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        LabeledContent("剩余时间", value: remainingLabel(wake.remaining(for: session)))
                            .monospacedDigit()
                        LabeledContent("预计结束", value: wake.endLabel(for: session))
                    }
                    Button(wake.failure == .stop ? "重试提前结束" : "提前结束", systemImage: "moon.zzz") {
                        wake.stop(session.id)
                    }
                    .help("释放临时保持唤醒请求")
                }
            } else {
                Picker("保持时长", selection: $minutes) {
                    ForEach(TemporaryWake.durations, id: \.self) { value in
                        Text("\(value) 分钟").tag(value)
                    }
                }
                .pickerStyle(.menu)
                .accessibilityLabel("临时保持唤醒时长")
                Button("开始保持唤醒", systemImage: "moon.stars") {
                    wake.start(minutes: minutes)
                }
            }
            if let failure = wake.failure {
                Label { Text(failure.rawValue) } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            }
        } header: {
            Text("临时保持唤醒")
        } footer: {
            Text("仅防止闲置时系统自动睡眠，屏幕仍可休眠。合盖、手动睡眠与电源策略仍可能生效。关闭窗口后继续，退出寸空间时结束。")
        }
        .onAppear { wake.checkDeadline() }
    }

    private func remainingLabel(_ duration: Duration) -> String {
        let components = duration.components
        let seconds = Int(components.seconds) + (components.attoseconds > 0 ? 1 : 0)
        let hours = seconds / 3_600
        let minutes = (seconds % 3_600) / 60
        let remainder = seconds % 60
        if hours > 0 { return "\(hours) 小时 \(minutes) 分 \(remainder) 秒" }
        if minutes > 0 { return "\(minutes) 分 \(remainder) 秒" }
        return "\(remainder) 秒"
    }
}
