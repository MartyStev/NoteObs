import AppKit

/// The thinking behind markdown styling, kept apart from the text view so it can be checked
/// without a running app: which span of the document a change actually touches, and which spans
/// inside that range are links.
enum MarkdownStyling {
    static let linkRegex = try? NSRegularExpression(
        pattern: #"(?:https?://|obsidian://|mailto:)[^\s<>"'`]+"#,
        options: .caseInsensitive
    )

    /// A single change bigger than this is treated as a document replacement, not typing.
    static let fullPassChangeThreshold = 4_096

    /// Link spans inside `range`, whose attributes are the only ones this app derives from content.
    static func linkRanges(in text: NSString, scanning range: NSRange) -> [NSRange] {
        guard range.length > 0, let regex = linkRegex else { return [] }
        let fragment = text.substring(with: range)
        return regex.matches(in: fragment, range: NSRange(location: 0, length: range.length)).map {
            NSRange(location: range.location + $0.range.location, length: $0.range.length)
        }
    }

    /// Re-attributes `target`: plain colour and font first, then the links found inside it. Old link
    /// attributes are cleared in the same pass, so deleting a URL also removes its styling.
    static func applyStyling(
        to textStorage: NSTextStorage,
        text: NSString,
        target: NSRange,
        font: NSFont,
        color: NSColor
    ) {
        textStorage.beginEditing()
        textStorage.addAttribute(.foregroundColor, value: color, range: target)
        textStorage.addAttribute(.font, value: font, range: target)
        textStorage.removeAttribute(.link, range: target)
        textStorage.removeAttribute(.underlineStyle, range: target)

        for range in linkRanges(in: text, scanning: target) {
            guard let url = URL(string: text.substring(with: range)) else { continue }
            textStorage.addAttribute(.link, value: url, range: range)
            textStorage.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: range)
        }
        textStorage.endEditing()
    }
}

/// TextKit reports the changed UTF-16 span while it processes each edit. Retain the range until
/// textDidChange instead of diffing two complete strings on every keystroke.
final class MarkdownStylingTracker: NSObject, NSTextStorageDelegate {
    private var styledFont: NSFont?
    private var pending: NSRange?
    private var multipleEdits = false
    var hasPendingCharacters: Bool { pending != nil }

    func textStorage(
        _ textStorage: NSTextStorage,
        willProcessEditing editedMask: NSTextStorageEditActions,
        range editedRange: NSRange,
        changeInLength delta: Int
    ) {
        // Attribute fixing can expand the reported range by didProcessEditing.
        guard editedMask.contains(.editedCharacters) else { return }
        // IME composition and grouped edits can invalidate offsets from an earlier notification.
        if pending != nil { multipleEdits = true }
        pending = editedRange
    }

    func rangeToRestyle(in text: NSString, font: NSFont, forcingFullPass: Bool) -> NSRange? {
        defer {
            styledFont = font
            pending = nil
            multipleEdits = false
        }
        guard text.length > 0 else { return nil }
        let full = NSRange(location: 0, length: text.length)
        guard !forcingFullPass, !multipleEdits, font == styledFont,
              let range = pending, range.location <= text.length,
              range.length <= text.length - range.location,
              range.length <= MarkdownStyling.fullPassChangeThreshold else { return full }

        // Include the paragraph at the end of an insertion. A newline may have split a link,
        // leaving its old attributes on the second half. A deletion can join two paragraphs.
        let end = NSRange(location: NSMaxRange(range), length: 0)
        return NSUnionRange(text.paragraphRange(for: range), text.paragraphRange(for: end))
    }
}
