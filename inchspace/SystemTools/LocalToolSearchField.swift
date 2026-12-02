import SwiftUI

struct LocalToolSearchField: View {
    let prompt: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding?
    @FocusState private var localFocus: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain)
                .focused(focus ?? $localFocus)
            if !text.isEmpty {
                Button("清除搜索", systemImage: "xmark.circle.fill") { text = "" }
                    .labelStyle(.iconOnly)
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 34)
        .background(.background.opacity(0.6), in: Capsule())
        .overlay {
            let focused = (focus ?? $localFocus).wrappedValue
            Capsule().strokeBorder(focused ? AppPalette.pine : .primary.opacity(0.12), lineWidth: focused ? 1.5 : 1)
                .allowsHitTesting(false)
        }
    }
}
