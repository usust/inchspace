//
//  AppRepairView.swift
//  inchspace
//

import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct AppRepairView: WorkspacePage {
    @ObservedObject var model: AppRepairViewModel
    var onInspection: ((Int, Int, Int) -> Void)?
    @ObservedObject private var petRoute = PetFileRoute.shared
    @State private var isDropTargeted = false
    @State private var showsRepairConfirmation = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @SceneSelection<String>("repair.selections") private var selection
    @State private var repairTargets: [URL] = []
    @FocusState private var queueFocused: Bool
    private var busy: Bool { model.working }
    private var selectedURLs: [URL] { model.urls.filter { selection.contains($0.path) && model.reports[$0] != nil } }


    var pageContent: some View {
        AppPage(.form) {
            if let error = model.presentedError {
                AppBanner(error.message, severity: .error, retry: selectApplication)
            }
            AppBatchFeedback(operation: model.inspection).disabled(model.repairBatch.running || model.phase == .repairing)
            AppBatchFeedback(operation: model.repairBatch).disabled(model.inspection.running)
            if model.urls.count > 1 { reportQueue }
            if model.urls.count <= 1 || selection.count == 1 { content }
        }
        .contentShape(Rectangle())
        .onChange(of: petRoute.id(for: .appRepair), initial: true) { _, _ in
            guard let url = petRoute.take(.appRepair) else { return }
            guard !busy else {
                model.presentedError = PresentedError(title: "无法检测", message: "请先等待当前检测完成。")
                return
            }
            model.inspect([url])
        }
        .overlay {
            if isDropTargeted { RoundedRectangle(cornerRadius: AppTokens.radiusCard).strokeBorder(Color.accentColor, lineWidth: 2).padding(8).allowsHitTesting(false) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !busy else { return false }
            guard urls.contains(where: { $0.pathExtension.lowercased() == "app" }) else {
                model.presentedError = PresentedError(title: "无法检测", message: "请拖入 .app 应用。")
                return false
            }
            model.presentedError = nil
            model.inspect(urls)
            return true
        } isTargeted: { isDropTargeted = $0 }
        .animation(reduceMotion ? nil : AppMotion.feedback, value: isDropTargeted)
        .appWindowToolbar(.appRepair, subtitle: "检查应用结构、签名、架构和隔离状态") {
            Button(model.report == nil ? "选择应用…" : "更换应用…", systemImage: "folder", action: selectApplication)
                .labelStyle(.titleAndIcon)
                .disabled(busy).help(busy ? "正在处理当前应用" : "选择本机应用以检测")
                .accessibilityLabel(model.report == nil ? "选择要检测的应用" : "更换检测应用")
        }
        .onChange(of: model.working, initial: true) { _, working in
            guard !working, !model.urls.isEmpty else { return }
            let issues = model.reports.values.filter { !$0.removalPassedValidation }.count
            onInspection?(model.reports.count, issues, model.failures.count)
        }
        .onChange(of: model.phase) { previous, phase in
            if previous == .inspecting, let url = selectedURLs.first, selectedURLs.count == 1 { model.showReport(for: url) }
            guard let report = model.report else { return }
            if previous == .inspecting && phase == .ready { AccessibilityNotification.Announcement("\(report.displayName) 检测完成。\(report.summary)").post() }
            if phase == .repaired { AccessibilityNotification.Announcement(report.removalResultTitle).post() }
        }
        .appCommands {
            if !busy { AppCommand("选择检测应用…", key: "n", action: selectApplication) }
            if !busy, !selectedURLs.isEmpty { AppCommand("移除所选 \(selectedURLs.count) 个应用的隔离属性…") { repairTargets = selectedURLs } }
        }
        .alert("移除 \(repairTargets.count) 个应用的下载隔离属性？", isPresented: Binding(get: { !repairTargets.isEmpty }, set: { if !$0 { repairTargets = [] } }), presenting: repairTargets) { urls in
            Button("移除隔离属性", role: .destructive) { model.repair(urls) { succeeded in selection.subtract(succeeded.map(\.path)); queueFocused = true } }
            Button("取消", role: .cancel) {}
        } message: { urls in
            Text(AppBatchConfirmation.message(names: urls.map(\.lastPathComponent), consequence: "仅对来源可信的应用使用。将递归移除下载隔离属性，刷新 Launch Services 并重新验证，可能请求管理员授权。此操作可能绕过下载隔离触发的安全检查，不会修复签名或授予隐私权限。"))
        }
        .confirmationDialog(
            "移除“\(model.report?.displayName ?? "应用")”的隔离属性？",
            isPresented: $showsRepairConfirmation,
            titleVisibility: .visible
        ) {
            Button("移除下载隔离属性", role: .destructive) { model.repair() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅对来源可信的应用使用。将递归移除下载隔离属性，刷新 Launch Services 并重新验证；这可能绕过下载隔离触发的安全检查，但不会修复签名、清除系统拦截提示或授予本地网络等隐私权限。不会重签名或关闭系统安全功能；必要时请求管理员授权。")
        }
    }

    private var reportQueue: some View {
        AppSection("检测结果") {
            List(model.urls, id: \.path, selection: $selection) { url in
                HStack { Text(model.reports[url]?.displayName ?? url.lastPathComponent); Spacer()
                    Text(model.reports[url]?.summary ?? model.failures[url] ?? (busy ? "等待检测" : "未执行")).foregroundStyle(.secondary)
                }.tag(url.path).help(url.path)
            }
            .listStyle(.inset).frame(height: min(220, CGFloat(model.urls.count * 35 + 12)))
            .focused($queueFocused)
            .appSelection($selection, visible: model.urls.map(\.path))
            .onChange(of: selection) { _, ids in if ids.count == 1, let url = model.urls.first(where: { ids.contains($0.path) }) { model.showReport(for: url) } }
            .contextMenu(forSelectionType: String.self) { ids in
                if ids.isEmpty { Button("全选应用") { selection = Set(model.urls.map(\.path)) } }
                else {
                    AppCopyButton("复制应用路径", text: { ids.sorted().joined(separator: "\n") })
                    let targets = model.urls.filter { ids.contains($0.path) && model.reports[$0] != nil }
                    Button("移除所选应用的隔离属性…", role: .destructive) { repairTargets = targets }.disabled(busy || targets.isEmpty)
                }
            } primaryAction: { ids in if ids.count == 1, let url = model.urls.first(where: { ids.contains($0.path) }) { model.showReport(for: url) } }
            if !selection.isEmpty {
                AppBatchBar(count: selection.count, clear: { selection.removeAll() }) {
                    Button("移除隔离属性…", role: .destructive) { repairTargets = selectedURLs }.disabled(busy || selectedURLs.isEmpty)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .empty:
            AppEmptyState("拖入应用以开始检测", symbol: "app.dashed", description: "从访达拖入 .app 文件，或从本机选择应用。", actionTitle: "选择应用…", action: selectApplication)
        case .inspecting:
            ProgressView("正在检查应用结构、签名、架构与隔离状态…")
        case .ready, .repairing, .repaired:
            if let report = model.report {
                AppCard {
                    HStack(spacing: 12) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: report.url.path))
                            .resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(report.displayName).font(.headline)
                            Text([report.version.map { "版本 \($0)" }, report.bundleIdentifier].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(.secondary)
                            Text(report.url.path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                    }
                }
                actionCard(report)
                findings(report)
                privacyGuidance
            }
        }
    }

    private func selectApplication() { model.presentedError = nil; model.selectApplication() }

    private var findingGroups: [(String, [String])] {
        [("结构", ["structure"]), ("签名与系统验证", ["signature", "integrity", "gatekeeper"]),
         ("架构", ["architecture"]), ("隔离属性", ["quarantine"])]
    }

    private func findings(_ report: AppRepairReport) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(findingGroups, id: \.0) { title, ids in
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(report.findings.filter { ids.contains($0.id) }) { finding in
                        VStack(alignment: .leading, spacing: 4) {
                            AppStatusBadge(finding.title, severity: severity(finding.kind))
                            if let detail = finding.detail {
                                Text(detail).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                            }
                        }
                    }
                    if title != findingGroups.last?.0 { Divider() }
                }
            }
        }
    }

    private func actionCard(_ report: AppRepairReport) -> some View {
        AppCard {
            VStack(alignment: .leading, spacing: 8) {
                if model.phase == .repairing { ProgressView("正在移除隔离属性并验证…").controlSize(.small) }
                else if model.phase == .repaired {
                    AppStatusBadge(report.removalResultTitle, severity: severity(report.removalResultKind))
                    Text(report.removalResultDetail).font(.callout).foregroundStyle(.secondary)
                    Button("打开应用", action: model.openApplication).buttonStyle(.bordered)
                } else {
                    Text(report.summary).font(.headline)
                    let issues = report.findings.filter { $0.id != "quarantine" && ($0.kind == .failure || $0.kind == .warning) }
                    if !issues.isEmpty {
                        Text(issues.map(\.title).joined(separator: "、")).font(.callout).fixedSize(horizontal: false, vertical: true)
                        Text("移除隔离属性无法解决这些问题。建议先从开发者官方渠道获取已签名并公证的版本。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Text(report.needsRepair && report.structureIsValid ? "此操作只移除下载隔离属性，并刷新系统中的应用注册信息。" : "当前没有可由本工具安全自动修复的项目。")
                        .font(.callout).foregroundStyle(.secondary)
                    Button("移除隔离属性…") { showsRepairConfirmation = true }.buttonStyle(.bordered)
                        .disabled(!report.needsRepair || !report.structureIsValid)
                        .help(!report.structureIsValid ? "应用结构不完整" : (report.needsRepair ? "查看变更并确认" : "应用没有下载隔离属性"))
                }
            }
        }
    }

    private var privacyGuidance: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                Text("移除下载隔离属性不会授予本地网络、辅助功能或屏幕录制权限，也不保证系统设置中的“已阻止”提示消失。签名完整性检查通过，也不等于应用来自已验证的开发者。")
                Text("若应用仍被阻止，优先从开发者官方渠道获取已签名并公证的版本。仅在确认来源可信后，才考虑在系统设置 → 隐私与安全性中使用“仍要打开”。")
                Text("若无法访问本地网络，请在系统设置 → 隐私与安全性 → 本地网络中检查该应用的开关。若没有条目，重新打开应用并实际触发局域网访问；仍无提示或连接失败时，需要进一步检查应用本身。不要通过强制重签名或清空所有隐私授权来处理。")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.top, 8)
        } label: {
            Label("安全与隐私说明", systemImage: "hand.raised").font(.headline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func severity(_ kind: AppRepairFindingKind) -> AppSeverity {
        switch kind {
        case .success: .success
        case .warning: .warning
        case .failure: .error
        case .information: .info
        }
    }
}
