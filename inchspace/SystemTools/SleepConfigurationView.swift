import SwiftUI
import AppKit

struct SleepConfigurationView: WorkspacePage {
    @State private var configuration = SleepConfiguration()
    @State private var current: SleepConfiguration?
    @State private var busy = false
    @State private var message: String?
    @State private var failed = false
    @State private var confirmsChanges = false
    private let times = [0, 1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180]

    private var changes: [String] {
        guard let current else { return [] }
        let fields = [("电池供电 · 系统睡眠", current.batterySleep, configuration.batterySleep),
                      ("电池供电 · 屏幕休眠", current.batteryDisplay, configuration.batteryDisplay),
                      ("接通电源 · 系统睡眠", current.powerSleep, configuration.powerSleep),
                      ("接通电源 · 屏幕休眠", current.powerDisplay, configuration.powerDisplay)]
        return fields.compactMap { label, old, new in
            old == new ? nil : "\(label)　\(timeLabel(old)) → \(timeLabel(new))"
        }
    }

    var pageContent: some View {
        content
        .appWindowToolbar(.sleepConfiguration, subtitle: "按供电方式设置休眠时间") {
            if busy { ProgressView("正在处理电源配置").controlSize(.small) }
            Button("重新读取", systemImage: "arrow.clockwise", action: load)
                .disabled(busy).help(busy ? "正在处理配置" : "读取当前电源配置")
                .accessibilityLabel("重新读取电源配置")
            Button("应用配置…", systemImage: "checkmark", action: { confirmsChanges = true })
                .labelStyle(.titleAndIcon).accessibilityLabel("应用电源配置")
                .appPrimaryToolbarAction().disabled(busy || changes.isEmpty)
                .help(busy ? "正在处理电源配置" : changes.isEmpty ? "调整休眠时间后可应用配置" : "检查更改并应用配置")
        }
        .appCommands {
            if !busy { AppCommand("重新读取", key: "r", modifiers: .command, action: load) }
            if !busy && !changes.isEmpty { AppCommand("应用配置…") { confirmsChanges = true } }
        }
        .confirmationDialog("应用以下电源配置？", isPresented: $confirmsChanges, titleVisibility: .visible) {
            Button("应用配置", action: apply)
            Button("取消", role: .cancel) {}
        } message: { Text(changes.joined(separator: "\n")) }
        .task { if current == nil { load() } }
    }

    private var retryAction: (() -> Void)? {
        guard failed else { return nil }
        return { load() }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let message {
                AppBanner(message, severity: failed ? .error : .success, retry: retryAction)
                    .padding(.horizontal, 20).padding(.top, 16)
            }
            Form {
                Section("电池供电") {
                    timePicker("系统睡眠", value: $configuration.batterySleep)
                    timePicker("屏幕休眠", value: $configuration.batteryDisplay)
                }
                Section("接通电源") {
                    timePicker("系统睡眠", value: $configuration.powerSleep)
                    timePicker("屏幕休眠", value: $configuration.powerDisplay)
                }
                Section {
                    DisclosureGroup("查看配置命令") {
                        Text(configuration.commands).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                        Button("复制命令", systemImage: "doc.on.doc") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(configuration.commands, forType: .string)
                        }
                    }
                } footer: { Text("应用配置时 macOS 会请求管理员授权。实际休眠时间受机型与系统策略影响。") }
            }
            .formStyle(.grouped)
        }
        .frame(maxWidth: AppTokens.formWidth).frame(maxWidth: .infinity)
    }

    private func timeLabel(_ value: Int) -> String { value == 0 ? "永不" : "\(value) 分钟" }

    private func timePicker(_ title: String, value: Binding<Int>) -> some View {
        Picker(title, selection: value) {
            ForEach(Array(Set(times + [value.wrappedValue])).sorted(), id: \.self) { minutes in
                Text(timeLabel(minutes)).tag(minutes)
            }
        }
        .disabled(busy || current == nil)
        .help(busy ? "正在处理电源配置" : current == nil ? "需先读取系统配置" : title)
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
        guard !busy, !changes.isEmpty else { return }
        busy = true
        let requested = configuration
        Task {
            defer { busy = false }
            do {
                try await Task.detached { try requested.apply() }.value
                let value = try await Task.detached { try SleepConfiguration.load() }.value
                current = value
                configuration = value
                failed = false
                message = "配置已应用，已重新读取系统设置。"
            } catch { failed = true; message = error.localizedDescription }
        }
    }
}
