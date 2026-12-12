//
//  UpdateSettingsSection.swift
//  inchspace
//

import AppKit
import SwiftUI

struct UpdateSettingsSection: View {
    @ObservedObject var updateManager: UpdateManager

    var body: some View {
        Section("关于") {
            HStack(spacing: 12) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 44, height: 44)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(AppVersion.appName)
                        .font(.headline)
                    Text("版本 \(AppVersion.displayVersion)")
                        .foregroundStyle(.secondary)
                }

            }.padding(.vertical, 4)
            DisclosureGroup("Xen 集群支持范围") {
                Text("可浏览集群资源、管理虚拟机和设备。池级高可用、主机维护、虚拟机迁移或复制及批量删除尚未开放。")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        Section("软件更新") {
            LabeledContent("当前版本", value: AppVersion.displayVersion)
            LabeledContent("在线更新") {
                Button("检查更新…") { updateManager.checkForUpdates() }
                    .disabled(!updateManager.canCheckForUpdates)
                    .help(updateManager.canCheckForUpdates ? "检查新版本" : "更新服务尚未就绪")
            }
            Toggle(isOn: Binding(
                get: { updateManager.automaticallyChecksForUpdates },
                set: { updateManager.setAutomaticallyChecksForUpdates($0) }
            )) {
                SettingsPreferenceLabel(
                    title: "自动检查更新",
                    description: "定期检查是否有可用的新版本",
                    systemImage: "arrow.triangle.2.circlepath"
                )
            }
            .disabled(!updateManager.isConfigured)

            if !updateManager.isConfigured {
                Text("当前版本暂不支持在线更新。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
