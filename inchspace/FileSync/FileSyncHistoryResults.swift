import SwiftUI

struct FileSyncHistoryResults: View {
    let hits: [FileSyncHistorySearch.Hit]
    let cursor: FileSyncHistorySearch.Hit.ID?
    let locate: (FileSyncHistorySearch.Hit.ID) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(hits) { hit in row(hit).id(hit.id) }
                }.padding(4)
            }
            .clipShape(.rect(cornerRadius: AppTokens.radiusCard)).appSurface()
            .onChange(of: cursor, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
        }
    }

    private func row(_ hit: FileSyncHistorySearch.Hit) -> some View {
        let selected = hit.id == cursor
        let size = ByteCountFormatter.string(fromByteCount: hit.bytes, countStyle: .file)
        let info = "\(hit.path) · \(hit.status) · \(size)\n\(hit.name) · \(hit.versionLabel)\n\(hit.originalDirectory)"
        return Button { locate(hit.id) } label: {
            HStack(spacing: AppTokens.rowGap) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(verbatim: hit.path).font(.headline)
                        Spacer()
                        Text("\(hit.status) · \(size)").fixedSize().foregroundStyle(.secondary)
                    }
                    HStack {
                        Text(verbatim: hit.name)
                        Spacer()
                        Text(hit.versionLabel).monospacedDigit().fixedSize()
                    }.font(.callout)
                    Text(verbatim: hit.originalDirectory).font(.callout.monospaced()).foregroundStyle(.secondary)
                }.lineLimit(1).truncationMode(.middle)
                Image(systemName: "chevron.right").foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
            }
            .padding(.vertical, AppTokens.inlineGap).padding(.horizontal, AppTokens.rowGap)
            .background(selected ? Color.accentColor.opacity(0.14) : .clear, in: .rect(cornerRadius: AppTokens.radiusCard))
        }
        .buttonStyle(AppCardButtonStyle())
        .help("\(info)\n在对应版本中定位文件")
        .accessibilityLabel(info)
        .accessibilityHint("在对应版本中定位文件")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
