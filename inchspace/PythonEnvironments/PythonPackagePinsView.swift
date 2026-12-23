import AppKit
import SwiftUI

/// This view receives a completed inspection. It never asks the interpreter for packages.
struct PythonPackagePinsView: View {
    let snapshot: PythonPackageSnapshot
    let isCurrent: () -> Bool
    var pasteboard: () -> NSPasteboard = { .general }

    var body: some View {
        PythonPackagePinsPreview(snapshot: snapshot, isCurrent: isCurrent, pasteboard: pasteboard)
            .id(snapshot.id)
            .id(snapshot.environmentID)
    }
}

private struct PythonPackagePinsPreview: View {
    typealias Pins = PythonPackageRequirements.Pins

    let snapshot: PythonPackageSnapshot
    let isCurrent: () -> Bool
    let pasteboard: () -> NSPasteboard
    @Environment(\.dismiss) private var dismiss
    @State private var report: Pins?
    @State private var error: String?
    @State private var page = 0
    @State private var active = false
    @State private var feedback: (id: UUID, success: Bool)?

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.rowGap) {
            AppFeatureTitle("生成固定版本清单", subtitle: "完整快照 · \(snapshot.packages.count) 个包 · \(snapshot.fetchedAt.formatted(date: .abbreviated, time: .standard))",
                            subtitleLineLimit: 1, tool: .pythonEnvironments)
            Text("包含当前环境可见的第三方分发包，可能包含共享包和间接依赖。清单不含标准库、包来源或安装选项，不能保证重建相同的环境。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Group {
                if !isCurrent() {
                    ContentUnavailableView("模块清单已变化", systemImage: "arrow.clockwise",
                                           description: Text("请返回并重新生成清单。"))
                } else if let error {
                    ContentUnavailableView("无法生成完整清单", systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                } else if let report, report.total == 0 {
                    ContentUnavailableView("没有可列出的分发包", systemImage: "shippingbox",
                                           description: Text("本次读取成功，固定版本清单为空。"))
                } else if let report {
                    preview(report)
                } else {
                    ProgressView("正在生成清单…")
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            HStack(spacing: AppTokens.inlineGap) {
                if let feedback, isCurrent() {
                    Label(feedback.success ? "已复制完整清单" : "复制失败，请重试。",
                          systemImage: feedback.success ? "checkmark.circle" : "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(feedback.success ? Color.secondary : .red)
                        .task(id: feedback.id) {
                            try? await Task.sleep(for: .seconds(2))
                            guard !Task.isCancelled, self.feedback?.id == feedback.id else { return }
                            self.feedback = nil
                        }
                }
                Spacer(minLength: 0)
                Button("返回已安装模块") { active = false; dismiss() }.keyboardShortcut(.cancelAction)
                Button("复制完整清单", systemImage: "doc.on.doc", action: copy)
                    .buttonStyle(.borderedProminent).disabled(!canCopy)
                    .help("复制所有页的 name==version，每项一行，使用 LF 换行")
            }
        }
        .padding(AppTokens.compactMargin)
        .frame(width: 540, height: 460)
        .task {
            guard isCurrent() else { return }
            active = true
            do {
                let result = try await PythonPackageRequirements.generate(from: snapshot)
                guard !Task.isCancelled, active, isCurrent() else { return }
                report = result
            } catch {
                guard !Task.isCancelled, active, isCurrent() else { return }
                self.error = error.localizedDescription
            }
        }
        .onDisappear {
            active = false
            feedback = nil
            report = nil
            error = nil
        }
    }

    private var canCopy: Bool {
        guard active, let report, report.environmentID == snapshot.environmentID,
              report.snapshotID == snapshot.id, report.text != nil, report.issues.isEmpty,
              report.lines.count == report.total else { return false }
        return isCurrent()
    }

    private func copy() {
        guard canCopy, let report else { return }
        let success = report.copy(to: pasteboard(), ifCurrent: { canCopy })
        guard canCopy else { return }
        feedback = (UUID(), success)
    }

    private func preview(_ pins: Pins) -> some View {
        let issues = !pins.issues.isEmpty
        let count = issues ? pins.issues.count : pins.lines.count
        let size = PythonPackageRequirements.Page.size
        let pages = max(1, (count + size - 1) / size)
        let first = min(max(0, page) * size, count)
        let range = first..<min(first + size, count)
        return VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            HStack(spacing: AppTokens.inlineGap) {
                if issues {
                    Label("\(count) 项需核对", systemImage: "exclamationmark.triangle").font(.headline)
                } else {
                    Text("\(count) 行 · 按规范包名排序").font(.headline)
                }
                Spacer(minLength: 0)
                if pages > 1 {
                    Button("上一页") { if page > 0 { page -= 1 } }.disabled(page == 0)
                        .keyboardShortcut(.pageUp, modifiers: .command)
                    Text("\(page + 1)/\(pages) 页").font(.callout).monospacedDigit()
                    Button("下一页") { if page + 1 < pages { page += 1 } }.disabled(page + 1 >= pages)
                        .keyboardShortcut(.pageDown, modifiers: .command)
                }
            }
            if issues {
                Text("序号对应完整模块列表。为避免遗漏依赖，未生成部分清单。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                    ForEach(range, id: \.self) { index in
                        if issues {
                            let row = pins.issues[index]
                            Text("第 \(row.id) 项 · \(row.reason)").font(.callout)
                        } else {
                            Text(verbatim: pins.lines[index]).font(.body.monospaced())
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(AppTokens.rowGap)
            }
            .id(page).appSurface()
            .accessibilityLabel(issues ? "无法生成的条目" : "固定版本清单预览")
        }
    }
}
