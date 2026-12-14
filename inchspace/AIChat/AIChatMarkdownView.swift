import SwiftUI

struct AIChatMarkdownView: View {
    let text: String
    let didRender: () -> Void
    @State private var blocks: [AIChatMarkdown.Block] = []
    @State private var updates: AsyncStream<String>.Continuation?

    var body: some View {
        VStack(alignment: .leading, spacing: AppTokens.inlineGap) {
            ForEach(blocks.enumerated(), id: \.offset) { _, block in
                HStack(alignment: .firstTextBaseline, spacing: AppTokens.inlineGap) {
                    if let marker = block.marker {
                        Text(marker).monospacedDigit().foregroundStyle(.secondary)
                    }
                    content(block.content)
                }
                .padding(.leading, CGFloat(min(6, block.indent - (block.marker == nil ? 0 : 1))) * 20)
                .padding(.leading, block.quoted ? AppTokens.rowGap : 0)
                .overlay(alignment: .leading) {
                    if block.quoted { Capsule().fill(.tertiary).frame(width: 3) }
                }
            }
        }
        .lineSpacing(4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .onChange(of: text) { updates?.yield(text) }
        .task {
            // A long answer can take longer to parse than the interval between updates. Finish the
            // current pass, then render the most recent snapshot without queuing every token.
            let channel = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            updates = channel.continuation
            channel.continuation.yield(text)
            for await snapshot in channel.stream {
                let next = await AIChatMarkdown.render(snapshot)
                guard !Task.isCancelled else { return }
                blocks = next
                didRender()
            }
        }
    }

    @ViewBuilder private func content(_ value: AIChatMarkdown.Block.Content) -> some View {
        switch value {
        case .prose(let text, let level):
            if let level {
                Text(text).font(level == 1 ? AppTokens.pageTitle : level == 2 ? AppTokens.sectionTitle : .headline)
                    .padding(.top, 4).accessibilityAddTraits(.isHeader)
            } else {
                Text(text).font(.system(size: 14)).fixedSize(horizontal: false, vertical: true)
            }
        case .code(let language, let text):
            AIChatCodeBlockView(language: language, text: text)
        case .table(let table):
            tableView(table)
        case .divider:
            Divider()
        }
    }

    private func tableView(_ table: AIChatMarkdown.Table) -> some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                ForEach(table.rows.enumerated(), id: \.offset) { row, cells in
                    GridRow(alignment: .top) {
                        ForEach(cells.enumerated(), id: \.offset) { column, cell in
                            let alignment = table.columns[column].alignment
                            let horizontal: HorizontalAlignment = alignment == .right ? .trailing : alignment == .center ? .center : .leading
                            AIChatTableCell {
                                Text(cell).font(row == 0 ? .headline : .body)
                            }
                            .padding(.horizontal, AppTokens.rowGap).padding(.vertical, AppTokens.inlineGap)
                            .gridColumnAlignment(horizontal)
                        }
                    }
                    if row < table.rows.count - 1 {
                        Divider().opacity(row == 0 ? 1 : 0.4).gridCellUnsizedAxes(.horizontal)
                    }
                }
            }
            .background(AppTokens.surfaceInset, in: .rect(cornerRadius: AppTokens.radiusControl))
        }
    }
}

/// A horizontally scrolling Grid proposes an unbounded width. Measure wrapped text at its
/// actual column width so the row reserves space for every line, even during streaming.
private struct AIChatTableCell: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let cell = subviews.first else { return .zero }
        let width = min(248, ceil(cell.sizeThatFits(.unspecified).width))
        let wrapped = cell.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: ceil(wrapped.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: nil))
    }
}
