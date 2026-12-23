import AppKit
import SwiftUI

struct AppLanguageLookupView: View {
    let lookup: AppLanguageLookup
    let isCurrent: Bool
    let selectDeclaring: (String) -> Bool
    let close: () -> Void
    var width: CGFloat = AppTokens.sheetWide
    @State private var search = ""
    @State private var selected: String?
    @State private var showsDeclared = true
    @State private var invalidated = false

    var body: some View {
        let matches = lookup.matches(search)
        let active = matches.first { $0.id == selected } ?? matches.first
        let stale = invalidated || !isCurrent
        AppEditorSheet("按语言查找应用", subtitle: "查询范围 · \(lookup.scopeTitle)", width: width, tool: .appLanguage) {
            VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
                HStack {
                    LocalToolSearchField(prompt: "搜索语言名称或代码", text: $search, focusRequest: 1,
                                         findTitle: "搜索语言名称或代码", onCancel: cancel, onMove: { step in
                        guard let index = matches.firstIndex(where: { $0.id == active?.id }) else { return false }
                        selected = matches[max(0, min(index + step, matches.count - 1))].id
                        return true
                    }, literalInput: true)
                    .disabled(lookup.languages.isEmpty)
                    Spacer(minLength: 0)
                    Text("语言 \(matches.count) / \(lookup.languages.count)").monospacedDigit().font(.callout).fixedSize()
                }
                HStack(spacing: 0) {
                    if matches.isEmpty && !lookup.languages.isEmpty {
                        VStack(spacing: AppTokens.inlineGap) {
                            Text("没有匹配的语言").foregroundStyle(.secondary)
                            Button("清除搜索") { search = "" }
                        }.frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        languageList(matches, active: active)
                            .frame(width: min(216, width * 0.36))
                        Divider()
                        if let active { applications(for: active) }
                        else { appList(lookup.applications) }
                    }
                }.frame(height: 205).appSurface()
                if stale {
                    Label("应用列表或查询范围已变化，请关闭并重新打开。", systemImage: "exclamationmark.triangle")
                        .font(.callout)
                } else if !showsDeclared, active != nil {
                    Text("未声明的应用仅供查看。切回“已声明”后可在列表中选中对应应用。")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("声明包含开发语言，不保证完整翻译。此处只更改列表选择。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.padding(.horizontal, AppTokens.compactMargin).padding(.bottom, AppTokens.rowGap)
        } footer: {
            Button("关闭", action: close)
            Button("在列表选中 \(active?.count ?? 0) 个已声明应用") {
                guard let active, showsDeclared, !invalidated else { return }
                if !selectDeclaring(active.id) { invalidated = true }
            }
            .buttonStyle(.borderedProminent).disabled(active == nil || stale || !showsDeclared)
        }
        .onChange(of: isCurrent) { _, current in if !current { invalidated = true } }
        .onChange(of: active?.id) { showsDeclared = true }
        .onExitCommand(perform: cancel)
    }

    private func cancel() {
        guard (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() != true else { return }
        if search.isEmpty { close() } else { search = "" }
    }

    @ViewBuilder
    private func languageList(_ matches: [AppLanguageLookup.Language], active: AppLanguageLookup.Language?) -> some View {
        if lookup.languages.isEmpty {
            Text("这些应用均未声明语言").font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).padding(AppTokens.inlineGap)
        } else {
            ScrollViewReader { proxy in
                List(matches, selection: Binding(get: { active?.id }, set: { selected = $0 })) { language in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: language.name).lineLimit(1)
                            Text(verbatim: language.id).font(.caption.monospaced()).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                        Text("\(language.count)").font(.callout).monospacedDigit().fixedSize()
                    }.tag(language.id).help("\(language.name) · \(language.id) · \(language.count) 个应用已声明")
                }
                // Replacing the results avoids reentering NSTableView's delegate when
                // Escape restores the full list while the field editor has focus.
                .id(search).listStyle(.inset).accessibilityLabel("语言和已声明的应用数量")
                .task(id: active?.id) {
                    await Task.yield()
                    if !Task.isCancelled, let id = active?.id { proxy.scrollTo(id) }
                }
            }
        }
    }

    private func applications(for language: AppLanguageLookup.Language) -> some View {
        let rows = lookup.applications.filter { $0.languages.contains(language.id) == showsDeclared }
        return VStack(spacing: 0) {
            Picker("声明状态", selection: $showsDeclared) {
                Text("已声明 \(language.count)").tag(true)
                Text("未声明 \(lookup.applications.count - language.count)").tag(false)
            }.pickerStyle(.segmented).labelsHidden().padding(AppTokens.inlineGap)
            if rows.isEmpty {
                Text("全部应用均已声明此语言").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                appList(rows).id(language.id)
            }
        }
    }

    private func appList(_ apps: [LanguageApplication]) -> some View {
        List(apps) { app in
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: app.name).lineLimit(1).fontWeight(.medium)
                Text(verbatim: app.url.path).font(.caption.monospaced()).foregroundStyle(.secondary)
                    .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                if app.bundleIdentifier?.isEmpty != false {
                    Text("无应用标识，无法单独设置语言").font(.caption)
                }
            }.help("\(app.name)\n\(app.url.path)")
        }.listStyle(.inset).accessibilityLabel("应用名称与路径")
    }
}
