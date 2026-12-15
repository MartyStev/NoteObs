import Foundation

/// Markdown checklist items: where a line's box is, and what the line becomes when it is toggled.
/// Kept apart from the text view so it can be checked without a running app.
enum Checklist {
    private static let unchecked = "- [ ] "
    private static let checked = "- [x] "
    private static let markerLength = 6

    /// Leading indentation. Only spaces and tabs count, so its length is the same in characters and
    /// in the UTF-16 units the text view measures with.
    private static func indentLength(of line: String) -> Int {
        line.prefix { $0 == " " || $0 == "\t" }.count
    }

    private static func isChecked(_ body: Substring) -> Bool {
        body.hasPrefix(checked) || body.hasPrefix("- [X] ")
    }

    /// The UTF-16 range of the box — `[ ]` or `[x]` — inside `line`, when the line is a checklist item.
    /// Only a click on the box toggles it; the space before the item text stays a caret position.
    static func boxRange(in line: String) -> NSRange? {
        let indent = indentLength(of: line)
        let body = line.dropFirst(indent)
        guard body.hasPrefix(unchecked) || isChecked(body) else { return nil }
        return NSRange(location: indent + 2, length: 3)
    }

    /// The line with its item toggled: checked and unchecked swap; a bullet or plain text becomes an
    /// unchecked item. Indentation, the rest of the line and its line ending are kept as they are.
    static func toggled(_ line: String) -> String {
        let indent = String(line.prefix(indentLength(of: line)))
        let body = line.dropFirst(indent.count)
        if body.hasPrefix(unchecked) {
            return indent + checked + String(body.dropFirst(markerLength))
        }
        if isChecked(body) {
            return indent + unchecked + String(body.dropFirst(markerLength))
        }
        for bullet in ["- ", "* ", "+ "] where body.hasPrefix(bullet) {
            return indent + unchecked + String(body.dropFirst(bullet.count))
        }
        return indent + unchecked + String(body)
    }
}

/// Only the paragraph at the insertion point is inspected, in TextKit's UTF-16 coordinates.
enum MarkdownList {
    struct Edit: Equatable {
        let range: NSRange
        let text: String
    }

    private static let marker = try? NSRegularExpression(
        pattern: #"^([ \t]*)(?:([-+*])[ \t]+(?:\[([ xX])\](?:[ \t]+|$))?|([0-9]{1,9})([.)])[ \t]+)"#
    )

    static func edit(in text: NSString, selection: NSRange) -> Edit? {
        guard selection.length == 0, selection.location >= 0, selection.location <= text.length else { return nil }
        var start = 0, end = 0, contentsEnd = 0
        text.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: selection)
        guard selection.location == contentsEnd, contentsEnd > start else { return nil }
        let line = text.substring(with: NSRange(location: start, length: contentsEnd - start))
        let source = line as NSString
        guard let match = marker?.firstMatch(in: line, range: NSRange(location: 0, length: source.length)) else {
            return nil
        }
        let indent = source.substring(with: match.range(at: 1))
        if match.range.length == source.length {
            let from = start + match.range(at: 1).length
            return Edit(range: NSRange(location: from, length: contentsEnd - from), text: "")
        }

        let next: String
        if match.range(at: 2).location != NSNotFound {
            let bullet = source.substring(with: match.range(at: 2))
            next = bullet + (match.range(at: 3).location == NSNotFound ? " " : " [ ] ")
        } else {
            let digits = source.substring(with: match.range(at: 4))
            guard let number = Int(digits), number < 999_999_999 else { return nil }
            let value = String(number + 1)
            let padding = String(repeating: "0", count: max(0, digits.count - value.count))
            next = padding + value + source.substring(with: match.range(at: 5)) + " "
        }
        // Reuse an existing line ending, including CRLF on the last line of a Windows file.
        var newline = "\n"
        if end > contentsEnd {
            newline = text.substring(with: NSRange(location: contentsEnd, length: end - contentsEnd))
        } else if start > 0 {
            let crlf = start >= 2 && text.character(at: start - 2) == 13 && text.character(at: start - 1) == 10
            newline = text.substring(with: NSRange(location: start - (crlf ? 2 : 1), length: crlf ? 2 : 1))
        }
        return Edit(range: selection, text: newline + indent + next)
    }
}
