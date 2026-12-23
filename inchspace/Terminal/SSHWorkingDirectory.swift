import Foundation
import SwiftTerm

struct SSHWorkingDirectory {
    let path: String
    let home: String?

    func matches(_ candidate: String?) -> Bool {
        guard let candidate else { return false }
        // Different Unicode normalizations can be distinct names on a remote filesystem.
        let resolved = Self.resolve(candidate, home: home)
        return resolved.utf8.elementsEqual(path.utf8)
    }

    // A shell's ~ belongs to this SFTP login. Never expand it against the Mac's home.
    static func resolve(_ path: String, home: String?) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        let base = home ?? "."
        if path == "~" || path == "~/" { return base }
        return (base == "/" ? "" : base) + path.dropFirst()
    }

    static func fromTitle(_ title: String) -> String? {
        guard let match = title.wholeMatch(of: #/[\w.-]+@[\w.-]+: *(.+)/#) else { return nil }
        return directory(match.1)
    }

    static func fromPrompt(in view: LocalProcessTerminalView) -> String? {
        let terminal = view.getTerminal()
        guard !terminal.isCurrentBufferAlternate else { return nil }

        // Read the rendered logical line at the live cursor. Colors and split PTY
        // reads have already been handled, and command output above it is ignored.
        var row = liveScreenStart(terminal) + terminal.getCursorLocation().y
        var lines = [String]()
        var length = 0
        while let line = terminal.bufferLine(atRow: row) {
            let text = line.translateToString(trimRight: true, skipNullCellsFollowingWide: true,
                                              characterProvider: terminal.getCharacter(for:))
            length += text.utf8.count
            guard length <= 8192 else { return nil }
            lines.append(text)
            if !line.isWrapped { break }
            row -= 1
        }
        let prompt = lines.reversed().joined()
        // Bash/Debian, zsh and bracketed prompts. A basename alone is ambiguous.
        if let identity = prompt.prefixMatch(of: #/(?:\([^)]+\) +)?[\w.-]+@[\w.-]+(?:: *| +)/#) {
            let tail = prompt[identity.range.upperBound...]
            // A prompt symbol can be part of the name (e.g. "100% done").
            // Prefer the complete prompt, then allow text being typed after it.
            guard let path = tail.wholeMatch(of: #/([~/].*)[#$%❯] */#)?.1
                    ?? tail.prefixMatch(of: #/([~/].*?)[#$%❯] /#)?.1 else { return nil }
            return directory(path.last == " " ? path.dropLast() : path)
        }
        if let match = prompt.prefixMatch(of: #/\[[\w.-]+@[\w.-]+ +([~/].*?)\] ?[#$%](?: |$)/#) {
            return directory(match.1)
        }
        return nil
    }

    private static func directory(_ path: Substring) -> String? {
        guard path.hasPrefix("/") || path == "~" || path.hasPrefix("~/"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        return String(path)
    }

    // SwiftTerm's getLine is relative to the scrolled viewport. Locate the end
    // of the live buffer without reading history or changing the scroll position.
    private static func liveScreenStart(_ terminal: SwiftTerm.Terminal) -> Int {
        var end = terminal.getTopVisibleRow() + terminal.rows
        guard terminal.bufferLine(atRow: end) != nil else { return terminal.getTopVisibleRow() }
        var limit = terminal.buffer.getCorrectBufferLength(terminal.rows)
        while end < limit {
            let mid = (end + limit) / 2
            if terminal.bufferLine(atRow: mid) == nil { limit = mid }
            else { end = mid + 1 }
        }
        return end - terminal.rows
    }
}
