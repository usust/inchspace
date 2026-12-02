import SwiftUI

struct EnvironmentDetailView: View {
    let variable: EnvironmentVariable
    let editableSources: [EnvironmentVariableSource]
    let onEdit: (EnvironmentVariableSource) -> Void
    let onCopy: (String) -> Void
    let onReveal: (URL) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            AppFeatureTitle(variable.name, subtitle: variable.sources.allSatisfy(\.isProcessEnvironment)
                            ? "只读" : (variable.managedByApp ? "由寸空间管理" : "来自用户配置"))
                .appFeatureHeaderBackground()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Text("当前值").font(.headline)
                            Spacer()
                            Button("复制值", systemImage: "doc.on.doc") { onCopy(variable.effectiveValue) }
                                .buttonStyle(.glass)
                        }
                        Text(variable.effectiveValue).font(.body.monospaced()).textSelection(.enabled)
                    }
                    .padding(16)
                    .appSurface()
                    VStack(alignment: .leading, spacing: 10) {
                        Text("来源").font(.headline)
                        VStack(spacing: 0) {
                            ForEach(Array(variable.sources.enumerated()), id: \.element.id) { index, source in
                                HStack {
                                    Image(systemName: source.isProcessEnvironment ? "app" : "doc.text")
                                        .foregroundStyle(.secondary).frame(width: 20)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(source.displayName)
                                        Text(source.isProcessEnvironment ? "App 启动时继承" : "第 \(source.line ?? 0) 行")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if !source.isEnabled {
                                        Text("已禁用").font(.caption).foregroundStyle(.orange)
                                    } else if source.isExportedToPath {
                                        Text("已加入 PATH").font(.caption).foregroundStyle(Color.accentColor)
                                    } else if source.isManaged {
                                        Text("已管理").font(.caption).foregroundStyle(Color.accentColor)
                                    } else if source.isProcessEnvironment {
                                        Text("只读").font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let url = source.fileURL {
                                        Button { onReveal(url) } label: { Image(systemName: "folder") }
                                            .buttonStyle(.borderless).help("在 Finder 中显示")
                                    }
                                }.padding(9)
                                if index < variable.sources.count - 1 { Divider() }
                            }
                        }
                    }
                    .padding(16)
                    .appSurface()
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }

            Divider()
            HStack {
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
                let enabledEditableSources = editableSources.filter(\.isEnabled)
                if enabledEditableSources.count == 1, let source = enabledEditableSources.first {
                    Button("编辑") { dismiss(); onEdit(source) }.buttonStyle(.glassProminent)
                } else if enabledEditableSources.count > 1 {
                    Menu("编辑来源…") {
                        ForEach(enabledEditableSources) { source in
                            Button(source.displayName) { dismiss(); onEdit(source) }
                        }
                    }
                }
            }
            .padding(AppLayout.pagePadding)
        }
        .frame(minWidth: 450, idealWidth: 560, minHeight: 340, idealHeight: 460)
        .background(AppPageBackground())
    }
}
