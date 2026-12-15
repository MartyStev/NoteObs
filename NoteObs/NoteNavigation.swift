import Foundation
import CryptoKit

/// TextKit and NSString both use UTF-16 offsets. Never convert a match via String.count.
struct NoteSearch: Sendable {
    struct Match: Equatable, Sendable {
        let slot: Int
        let range: NSRange
    }

    let query: String
    let matches: [Match]
    private(set) var position: Int
    var current: Match? { matches.indices.contains(position) ? matches[position] : nil }

    init(query: String = "", matches: [Match] = [], startingAt slot: Int = 0) {
        self.query = query
        self.matches = matches
        position = matches.firstIndex { $0.slot >= slot } ?? 0
    }

    mutating func step(backwards: Bool) {
        guard !matches.isEmpty else { return }
        position = (position + (backwards ? -1 : 1) + matches.count) % matches.count
    }

    @concurrent
    static func find(_ query: String, in texts: [String]) async -> [Match] {
        guard !query.isEmpty else { return [] }
        var result: [Match] = []
        for (index, string) in texts.enumerated() {
            let text = string as NSString
            var start = 0
            while start < text.length {
                if Task.isCancelled { return [] }
                let range = text.range(of: query, options: [.caseInsensitive],
                                       range: NSRange(location: start, length: text.length - start))
                guard range.location != NSNotFound, range.length > 0 else { break }
                result.append(Match(slot: index, range: range))
                start = NSMaxRange(range)
            }
        }
        return result
    }
}

/// Keep only insertion points in preferences. Save on navigation and exit, never per keystroke.
@MainActor
final class CursorPositions {
    private let preferences: SettingsStore?
    private var key: String?
    private var offsets: [String: Int] = [:]
    private var dirty = false

    init(preferences: SettingsStore?) {
        self.preferences = preferences
    }

    func useFolder(_ canonicalPath: String?) {
        let next = canonicalPath.map { path in
            "cursorPositions." + SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        guard next != key else { return }
        persist()
        key = next
        offsets = next.flatMap { preferences?.object(forKey: $0) as? [String: Int] } ?? [:]
    }

    func remember(_ offset: Int, slot: Int) {
        guard key != nil, offset >= 0, offset != NSNotFound, offsets[String(slot)] != offset else { return }
        offsets[String(slot)] = offset
        dirty = true
    }

    func insertionPoint(slot: Int, text: String) -> NSRange {
        let string = text as NSString
        var offset = min(max(0, offsets[String(slot)] ?? 0), string.length)
        if offset < string.length {
            offset = string.rangeOfComposedCharacterSequence(at: offset).location
        }
        return NSRange(location: offset, length: 0)
    }

    func persist() {
        guard let key, dirty else { return }
        preferences?.set(offsets, forKey: key)
        dirty = false
    }
}
