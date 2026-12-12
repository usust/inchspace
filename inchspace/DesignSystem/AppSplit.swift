import SwiftUI

enum AppSplitColumn { case leading, trailing }

struct AppSplit<Leading: View, Trailing: View>: View {
    let ideal: CGFloat
    let minLeading: CGFloat
    let minTrailing: CGFloat
    let savedColumn: AppSplitColumn
    let showsTrailing: Bool
    @AppStorage private var preferred: Double
    @GestureState private var translation: CGFloat = 0
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    init(storageKey: String, ideal: CGFloat, minLeading: CGFloat, minTrailing: CGFloat,
         savedColumn: AppSplitColumn = .leading, showsTrailing: Bool = true,
         @ViewBuilder leading: @escaping () -> Leading, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.ideal = ideal
        self.minLeading = minLeading
        self.minTrailing = minTrailing
        self.savedColumn = savedColumn
        self.showsTrailing = showsTrailing
        _preferred = AppStorage(wrappedValue: Double(ideal), storageKey)
        self.leading = leading
        self.trailing = trailing
    }

    var body: some View {
        GeometryReader { proxy in
            let savesLeading = savedColumn == .leading
            let total = max(0, proxy.size.width - 1)
            let upper = max(0, total - (savesLeading ? minTrailing : minLeading))
            let lower = min(savesLeading ? minLeading : minTrailing, upper)
            let direction: CGFloat = savesLeading ? 1 : -1
            let base = min(max(preferred, lower), upper)
            let width = min(max(base + direction * translation, lower), upper)
            let leadingWidth = showsTrailing ? (savesLeading ? width : total - width) : proxy.size.width
            HStack(spacing: 0) {
                leading().frame(width: leadingWidth).frame(maxHeight: .infinity).clipped()
                if showsTrailing {
                    Divider().frame(width: 1)
                    trailing().frame(width: max(0, total - leadingWidth)).frame(maxHeight: .infinity).clipped()
                }
            }
            .overlay(alignment: .leading) {
                if showsTrailing {
                    Color.clear.frame(width: 8).contentShape(Rectangle())
                        .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                        .onTapGesture(count: 2) { preferred = ideal }
                        .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                            .updating($translation) { value, state, _ in state = value.translation.width }
                            .onEnded { preferred = min(max(base + direction * $0.translation.width, lower), upper) })
                        .accessibilityElement().accessibilityLabel("调整分栏宽度").accessibilityValue("\(Int(width)) 点")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: preferred = min(base + 20, upper)
                            case .decrement: preferred = max(base - 20, lower)
                            @unknown default: break
                            }
                        }
                        .accessibilityAction(named: "恢复默认宽度") { preferred = ideal }
                        .offset(x: leadingWidth - 4)
                }
            }
        }
    }
}
