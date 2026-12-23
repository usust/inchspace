import AppKit
import SwiftUI

extension AIChatSearchExcerpt {
    var highlighted: AttributedString {
        var word = AttributedString(match)
        word.foregroundColor = .primary
        word.backgroundColor = Color.yellow.opacity(0.36)
        return AttributedString(before) + word + AttributedString(after)
    }
}

/// Keep the conversation (including scroll state and any live local card) mounted
/// behind this reader. Only the explicit open action changes the selected session.
struct AIChatSearchReader: View {
    let database: AIChatPersistence
    let match: AIChatSearchMatch
    let title: String
    let showingHistory: Bool
    let toggleHistory: () -> Void
    let close: () -> Void
    let open: (Int?) -> Void

    private struct Request: Equatable {
        var index = 0
        var backwards = false
        var retry = 0
    }

    @State private var request = Request()
    @State private var page: AIChatSearchPage?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: AppTokens.rowGap) {
                Button(showingHistory ? "收起会话列表" : "展开会话列表", systemImage: "sidebar.left", action: toggleHistory)
                    .buttonStyle(.plain).labelStyle(.iconOnly).font(.system(size: 16))
                    .help(showingHistory ? "收起会话列表" : "展开会话列表")
                Text(title).font(.system(size: 15, weight: .semibold)).lineLimit(1).help(title)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                Button("在原文中打开") { open(page?.sequence) }.disabled(page == nil)
                    .help("退出搜索并定位当前匹配消息")
                    .accessibilityIdentifier("aiChat.search.open")
                Button("退出搜索", systemImage: "xmark.circle.fill", action: close)
                    .buttonStyle(.plain).labelStyle(.iconOnly).font(.system(size: 17)).foregroundStyle(.secondary)
                    .help("退出搜索，返回原阅读位置（Esc）").accessibilityIdentifier("aiChat.search.close")
            }
            .padding(.horizontal, AppTokens.compactMargin).frame(height: 56)
            Divider()
            HStack(spacing: AppTokens.inlineGap) {
                Label(match.query, systemImage: "magnifyingglass").lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
                if match.sequences.isEmpty {
                    Text("仅标题匹配").fixedSize()
                } else {
                    Text("\(request.index + 1) / \(match.sequences.count) 条").monospacedDigit().fixedSize()
                        .accessibilityLabel("第 \(request.index + 1) 条匹配消息，共 \(match.sequences.count) 条")
                    Group {
                        Button("上一处", systemImage: "chevron.up") { move(backwards: true) }
                            .disabled(page == nil || (request.index == 0 && page?.previous == nil))
                            .help("上一处（⇧⌘G）")
                            .accessibilityIdentifier("aiChat.search.previous")
                        Button("下一处", systemImage: "chevron.down") { move(backwards: false) }
                            .disabled(page == nil || (request.index + 1 == match.sequences.count && page?.next == nil))
                            .help("下一处（⌘G）").accessibilityIdentifier("aiChat.search.next")
                    }
                    .labelStyle(.iconOnly)
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            .padding(.horizontal, AppTokens.compactMargin).frame(height: 40)
            .background(AppTokens.surfaceInset)
            .background {
                FindNavigationShortcuts(enabled: !match.sequences.isEmpty && page != nil) { step in
                    move(backwards: step < 0)
                }
            }
            if let error {
                AppEmptyState("无法定位这条消息", symbol: "text.magnifyingglass", description: error,
                              actionTitle: "重试", action: { request.retry += 1 })
            } else if let page {
                if page.lines.isEmpty {
                    AppEmptyState("标题匹配", symbol: "text.magnifyingglass", description: "这段对话还没有可预览的正文。")
                } else {
                    AIChatSearchText(page: page).frame(maxWidth: AppTokens.formWidth)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            Text(match.sequences.isEmpty ? "只读预览 · 最近消息" : "只读预览 · 匹配消息及上下文")
                .font(.callout).foregroundStyle(.secondary).frame(height: 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: request) {
            error = nil
            do {
                let value = try await database.searchPage(for: match, index: request.index, backwards: request.backwards)
                try Task.checkCancellation()
                page = value
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    @discardableResult
    private func move(backwards: Bool) -> Bool {
        guard page != nil else { return false }
        if page?.move(backwards: backwards) == true { return true }
        let index = request.index + (backwards ? -1 : 1)
        guard match.sequences.indices.contains(index) else { return false }
        page = nil
        request = Request(index: index, backwards: backwards)
        return true
    }
}

/// Render selectable source text, so that code, punctuation and Markdown markers
/// retain exact offsets. TextKit can reveal a match even deep inside one long line.
private struct AIChatSearchText: NSViewRepresentable {
    let page: AIChatSearchPage

    final class Coordinator {
        var pageID: UUID?
        var offset = 0
        var highlight: NSRange?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.autohidesScrollers = true
        if let text = scroll.documentView as? NSTextView {
            text.drawsBackground = false
            text.isEditable = false
            text.isSelectable = true
            text.textContainerInset = NSSize(width: 16, height: 18)
            text.setAccessibilityLabel("历史消息原文")
            text.setAccessibilityIdentifier("aiChat.search.text")
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView, let storage = text.textStorage else { return }
        let state = context.coordinator
        if state.pageID != page.id {
            let source = NSMutableAttributedString()
            let style = NSMutableParagraphStyle()
            style.lineSpacing = 4
            for line in page.lines {
                let author = line.role == .user ? "我" : "AI"
                let date = line.date.formatted(date: .abbreviated, time: .shortened)
                let focused = page.sequence == line.sequence
                source.append(NSAttributedString(string: "\(author)    ·    第 \(line.sequence) 条    ·    \(date)\n\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
                    .foregroundColor: focused ? NSColor.controlAccentColor : NSColor.secondaryLabelColor
                ]))
                if focused { state.offset = source.length }
                source.append(NSAttributedString(string: line.text + "\n\n", attributes: [
                    .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor, .paragraphStyle: style
                ]))
            }
            storage.setAttributedString(source)
            state.pageID = page.id
            state.highlight = nil
        }
        guard let range = page.highlight else { return }
        let target = NSRange(location: state.offset + range.location, length: range.length)
        guard state.highlight != target, NSMaxRange(target) <= storage.length else { return }
        if let previous = state.highlight {
            storage.removeAttribute(.backgroundColor, range: previous)
            storage.removeAttribute(.underlineStyle, range: previous)
        }
        storage.addAttributes([.backgroundColor: NSColor.systemYellow.withAlphaComponent(0.45),
                               .underlineStyle: NSUnderlineStyle.single.rawValue], range: target)
        state.highlight = target
        DispatchQueue.main.async { [weak text] in
            if state.highlight == target { text?.scrollRangeToVisible(target) }
        }
    }
}
