import SwiftUI
import AppKit

struct SleepConfigurationView: View {
    @State private var configuration = SleepConfiguration()
    @State private var busy = false
    @State private var message = ""
    private let times = [0, 1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120, 180]

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AppFeatureTitle("睡眠配置", subtitle: "按供电方式设置休眠时间")
                Spacer()
                Button("重新读取", systemImage: "arrow.clockwise", action: load)
                    .buttonStyle(.glass)
                Button("应用配置…", action: apply).buttonStyle(.glassProminent)
            }
            .appFeatureHeaderBackground()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 240), spacing: 14)], spacing: 14) {
                        powerProfile("电池供电", symbol: "battery.75percent", system: $configuration.batterySleep, display: $configuration.batteryDisplay)
                        powerProfile("接通电源", symbol: "powerplug", system: $configuration.powerSleep, display: $configuration.powerDisplay)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        HStack {
                            Label("配置命令", systemImage: "terminal").font(.headline)
                            Spacer()
                            Button("复制", systemImage: "doc.on.doc") {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(configuration.commands, forType: .string)
                                message = "配置命令已复制。"
                            }
                            .buttonStyle(.glass)
                        }
                        Text(configuration.commands)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Divider()
                        Label("应用配置时 macOS 会请求管理员授权。实际休眠时间可能受机型与系统策略影响。", systemImage: "lock")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(20)
                    .appSurface()
                    if !message.isEmpty { Text(message).font(.callout).foregroundStyle(.secondary).textSelection(.enabled) }
                }
                .padding(.horizontal, AppLayout.pagePadding)
                .padding(.bottom, AppLayout.pagePadding)
                .frame(maxWidth: 920)
                .frame(maxWidth: .infinity)
            }
        }
        .disabled(busy)
        .task { load() }
    }

    private func powerProfile(_ title: String, symbol: String, system: Binding<Int>, display: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                AppIconTile(symbol: symbol, size: 34)
                Text(title).font(.headline)
            }
            Divider()
            timePicker("系统睡眠", value: system)
            timePicker("屏幕休眠", value: display)
        }
        .padding(18)
        .appSurface()
    }

    private func timePicker(_ title: String, value: Binding<Int>) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Picker(title, selection: value) {
                ForEach(Array(Set(times + [value.wrappedValue])).sorted(), id: \.self) { minutes in
                    Text(minutes == 0 ? "永不" : "\(minutes) 分钟").tag(minutes)
                }
            }
            .labelsHidden().fixedSize()
        }
    }

    private func load() {
        busy = true
        Task {
            do {
                configuration = try await Task.detached { try SleepConfiguration.load() }.value
                message = "已读取当前配置。"
            } catch { message = error.localizedDescription }
            busy = false
        }
    }

    private func apply() {
        busy = true
        let requested = configuration
        Task {
            do {
                try await Task.detached { try requested.apply() }.value
                configuration = try await Task.detached { try SleepConfiguration.load() }.value
                message = "配置已应用，已重新读取系统设置。"
            } catch { message = "操作未完成：\(error.localizedDescription)" }
            busy = false
        }
    }
}
