import SwiftUI

struct ProjectResourceUsageSheet: View {
    struct Request: Identifiable {
        let id = UUID()
        let snapshot: ProjectResourceUsage.Snapshot
    }

    let request: Request
    let isCurrent: Bool
    let onClose: () -> Void

    @State private var report: ProjectResourceUsage?
    @State private var failed = false
    @State private var invalidated = false

    var body: some View {
        Group {
            if !isCurrent || invalidated {
                message {
                    ContentUnavailableView("项目或资源已变化", systemImage: "arrow.clockwise",
                                           description: Text("请关闭并重新打开资源引用，查看最新的关联。"))
                }
            } else if failed {
                message {
                    ContentUnavailableView("无法汇总资源引用", systemImage: "exclamationmark.triangle",
                                           description: Text("请检查项目的关联资源和启动项。"))
                }
            } else if let report {
                ProjectResourceUsageView(report: report, onClose: onClose)
            } else {
                message { ProgressView("正在汇总资源引用…") }
                    .task {
                        do {
                            let result = try await ProjectResourceUsage.build(request.snapshot)
                            guard !Task.isCancelled, !invalidated else { return }
                            report = result
                        } catch {
                            guard !Task.isCancelled, !invalidated else { return }
                            failed = true
                        }
                    }
            }
        }
        .onChange(of: isCurrent, initial: true) { _, current in
            // A later recovery must not restore the previous page or its expanded detail.
            if !current { invalidated = true; report = nil }
        }
    }

    private func message(@ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle("项目资源引用", tool: .projects)
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
            Button("关闭", action: onClose).keyboardShortcut(.cancelAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(AppTokens.compactMargin)
        .frame(width: 540, height: 460)
    }
}
