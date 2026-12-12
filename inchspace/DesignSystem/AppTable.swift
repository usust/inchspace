import SwiftUI

extension View {
    func appTable() -> some View {
        tableStyle(.inset(alternatesRowBackgrounds: false))
            .background(Color(nsColor: .controlBackgroundColor))
    }
}

/// Keeps dates compact in a column, with the complete local date available on hover and to VoiceOver.
struct AppTableDate: View {
    let date: Date?
    @Environment(\.locale) private var locale

    var body: some View {
        let full = date?.formatted(Date.FormatStyle(date: .long, time: .standard).locale(locale)) ?? "—"
        Text(date?.formatted(Date.FormatStyle().month(.defaultDigits).day().hour().minute().locale(locale)) ?? "—")
            .lineLimit(1).monospacedDigit().help(full).accessibilityLabel(full)
    }
}
