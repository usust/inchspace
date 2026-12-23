import AppKit

@MainActor
enum PrivateTextClipboard {
    static func write(_ text: String, to board: NSPasteboard) -> Bool {
        // Publish one marked item. The desktop pet checks these types before reading text.
        let item = NSPasteboardItem()
        guard item.setData(Data(), forType: .init("org.nspasteboard.ConcealedType")),
              item.setData(Data(), forType: .init("org.nspasteboard.TransientType")),
              item.setString(text, forType: .string) else { return false }
        let change = board.prepareForNewContents(with: .currentHostOnly)
        return board.writeObjects([item]) && board.changeCount == change
    }
}
