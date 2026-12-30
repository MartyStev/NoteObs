import CryptoKit
import Foundation
import os

/// Mirrors a slot's text outside the notes folder for as long as the write into that folder is
/// owed, and deletes the mirror once the folder confirms it.
///
/// The notes folder is a synced drive: it can be paused, plugged out, or replaced with an older
/// revision mid-write. If the app dies while a change is still queued, that change exists nowhere
/// else. A mirror that still exists at launch therefore means exactly one thing: the previous
/// session owed the folder a write.
///
/// Mirrors are scoped to the folder path they were owed to, so switching to a different folder
/// cannot present another folder's unwritten text as a recovery offer.
struct RecoveryStore: Sendable {
    let baseDirectory: URL
    let directoryURL: URL
    /// Older builds scoped mirrors by the raw path string, which can name the same folder
    /// differently. Those directories are still read, so an upgrade cannot hide a pending write.
    let legacyDirectories: [URL]

    // Shared only by the scopes of this editor. An inaccessible local directory
    // must not erase the user's only copy when opening or switching folders.
    private var memory = OSAllocatedUnfairLock(initialState: [URL: String]())
    var onMemoryChange: (@MainActor @Sendable () -> Void)?
    var hasMemoryDrafts: Bool { memory.withLock { !$0.isEmpty } }

    private func remember(_ text: String?, at url: URL) {
        let changed = memory.withLock { drafts in
            let wasEmpty = drafts.isEmpty
            drafts[url] = text
            return wasEmpty != drafts.isEmpty
        }
        if changed, let onMemoryChange { Task { @MainActor in onMemoryChange() } }
    }

    /// One queue for every scope: two views of the same folder must agree on the order a mirror
    /// was written and then discarded, which separate per-scope queues cannot promise.
    private static let ioQueue = DispatchQueue(label: "NoteObs.RecoveryStore", qos: .utility)

    init(baseDirectory: URL = RecoveryStore.defaultDirectoryURL(), scopingTo folderPath: String? = nil) {
        self.init(baseDirectory: baseDirectory, identity: folderPath.map(NotesFolderIdentity.init(path:)))
    }

    init(baseDirectory: URL, identity: NotesFolderIdentity?) {
        let primary = identity.map { Self.scopeDirectory(base: baseDirectory, key: $0.canonical) } ?? baseDirectory
        var legacy: [URL] = []
        if let identity {
            if identity.raw != identity.canonical {
                legacy.append(Self.scopeDirectory(base: baseDirectory, key: identity.raw))
            }
            // 0.6.1 combined a resolved hash with the name of the symlink. The link may no
            // longer exist, so discover its scope using that same hash in our local tree.
            let suffix = primary.lastPathComponent.suffix(13)
            let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
            let children = (try? FileManager.default.contentsOfDirectory(
                at: baseDirectory, includingPropertiesForKeys: Array(keys)
            )) ?? []
            for child in children where child.lastPathComponent.hasSuffix(suffix) {
                guard child.lastPathComponent != primary.lastPathComponent,
                      let values = try? child.resourceValues(forKeys: keys),
                      values.isDirectory == true, values.isSymbolicLink == false else { continue }
                legacy.append(child)
            }
        }
        self.baseDirectory = baseDirectory
        self.directoryURL = primary
        self.legacyDirectories = legacy
        try? FileManager.default.createDirectory(at: primary, withIntermediateDirectories: true)
    }

    /// `~/Library/Application Support/NoteObs/recovery` — deliberately not inside the notes folder,
    /// so a sync conflict or a rollback of the notes cannot erase the only copy of the text.
    static func defaultDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("NoteObs/recovery", isDirectory: true)
    }

    private static let log = Logger(subsystem: "dev.martystev.noteobs", category: "recovery")

    /// Builds before the rename to NoteObs kept their mirrors under `Application Support/TotClone`.
    /// A mirror still sitting there is text a folder is owed, so it is merged into the new tree even
    /// when that tree already exists: every mirror the new tree lacks moves over, and a mirror the new
    /// tree already has is archived outside the set of drafts read at launch.
    ///
    /// Answers how many entries were moved.
    @discardableResult
    static func adoptLegacyDirectory(
        legacy: URL = legacyDirectoryURL(),
        current: URL = defaultDirectoryURL()
    ) -> Int {
        guard isDirectory(legacy) else { return 0 }
        do {
            try FileManager.default.createDirectory(at: current, withIntermediateDirectories: true)
        } catch {
            log.error("Cannot create \(current.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            return 0
        }
        return merge(from: legacy, into: current)
    }

    private static func merge(from source: URL, into destination: URL) -> Int {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: source.path) else { return 0 }
        var moved = 0
        for name in names {
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            if !fileManager.fileExists(atPath: to.path) {
                do {
                    try fileManager.moveItem(at: from, to: to)
                    moved += 1
                } catch {
                    log.error("Cannot move mirror \(from.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
                }
            } else if isDirectory(from), isDirectory(to) {
                moved += merge(from: from, into: to)
            } else {
                // Moving the conflict out of the input tree prevents the next launch from
                // importing it again once the user has resolved the current version.
                let archive = destination.appendingPathComponent(".legacy-conflicts", isDirectory: true)
                do {
                    try fileManager.createDirectory(at: archive, withIntermediateDirectories: true)
                    let target = archive.appendingPathComponent("\(UUID().uuidString)-\(name)")
                    try fileManager.moveItem(at: from, to: target)
                } catch {
                    log.error("Cannot archive legacy draft: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
        // Only an emptied directory goes; anything left behind stays readable on disk.
        if (try? fileManager.contentsOfDirectory(atPath: source.path))?.isEmpty == true {
            try? fileManager.removeItem(at: source)
        }
        return moved
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    static func legacyDirectoryURL() -> URL {
        defaultDirectoryURL()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("TotClone/recovery", isDirectory: true)
    }

    /// Narrows this store to the mirrors owed to one notes folder.
    func scoped(to folderPath: String) -> RecoveryStore {
        scoped(to: NotesFolderIdentity(path: folderPath))
    }

    func scoped(to identity: NotesFolderIdentity) -> RecoveryStore {
        var next = RecoveryStore(baseDirectory: baseDirectory, identity: identity)
        next.memory = memory
        next.onMemoryChange = onMemoryChange
        return next
    }

    private static func scopeDirectory(base: URL, key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8))
        let fingerprint = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        let name = (key as NSString).lastPathComponent
        return base.appendingPathComponent("\(name.isEmpty ? "folder" : name)-\(fingerprint)", isDirectory: true)
    }

    // Each editing session owns only its own files. A launch can receive keystrokes before it
    // has read (or even been able to read) the folder and offered the previous session's drafts.
    private var sessionID = UUID()

    mutating func beginNewSession() {
        sessionID = UUID()
    }

    struct Draft: Sendable {
        let url: URL
        let text: String
    }

    private func fileURL(for index: Int) -> URL {
        directoryURL.appendingPathComponent("slot\(index + 1)-\(sessionID.uuidString).md")
    }

    private struct PendingMirror: Sendable {
        let id = UUID()
        var text: String
    }

    private static let queued = OSAllocatedUnfairLock(initialState: [URL: PendingMirror]())

    /// Keep a single queued snapshot of each draft. A writer already on disk finishes normally.
    /// A recovery decision always gets its own operation so its cleanup cannot be skipped.
    func mirror(text: String, index: Int, replacing previous: [URL] = []) {
        let url = fileURL(for: index)
        Self.queued.withLock { pending in
            if !previous.isEmpty {
                pending[url] = nil
                Self.ioQueue.async { write(text, to: url, replacing: previous) }
                return
            }
            if pending[url] != nil {
                pending[url]?.text = text
                return
            }
            let entry = PendingMirror(text: text)
            pending[url] = entry
            Self.ioQueue.async { [id = entry.id] in
                let latest: String? = Self.queued.withLock { items in
                    guard items[url]?.id == id else { return nil }
                    return items.removeValue(forKey: url)?.text
                }
                if let latest { write(latest, to: url, replacing: []) }
            }
        }
    }

    private func write(_ text: String, to url: URL, replacing previous: [URL]) {
        do {
            do {
                try text.write(to: url, atomically: true, encoding: .utf8)
            } catch {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try text.write(to: url, atomically: true, encoding: .utf8)
            }
            remember(nil, at: url)
            for old in previous where old != url {
                remember(nil, at: old)
                try? FileManager.default.removeItem(at: old)
            }
        } catch {
            remember(text, at: url)
            for old in previous where old != url { remember(nil, at: old) }
            RecoveryStore.log.error("Cannot mirror \(url.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)")
        }
    }

    func discard(index: Int) {
        discard(files: [fileURL(for: index)])
    }

    func discard(files: [URL]) {
        guard !files.isEmpty else { return }
        Self.queued.withLock { pending in
            for url in files { pending[url] = nil }
            Self.ioQueue.async {
                for url in files {
                    remember(nil, at: url)
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    /// Read both 0.6's slotN.md and the session-specific files. Ignore unrelated files, even if
    /// their names share a prefix, since a recovery decision can delete everything returned here.
    func drafts() -> [Int: [Draft]] {
        Self.ioQueue.sync {
            var result: [Int: [Draft]] = [:]
            let failed = memory.withLock { $0 }
            for directory in [directoryURL] + legacyDirectories {
                let files = (try? FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [.isRegularFileKey]
                )) ?? []
                let local = failed.keys.filter { $0.deletingLastPathComponent().path == directory.path }
                for url in Set(files).union(local).sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                    guard url.pathExtension == "md" else { continue }
                    let name = url.deletingPathExtension().lastPathComponent
                    let parts = name.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
                    guard let slot = parts.first, slot.hasPrefix("slot"),
                          let number = Int(slot.dropFirst(4)), number > 0, slot == "slot\(number)",
                          parts.count == 1 || UUID(uuidString: String(parts[1])) != nil else { continue }
                    let text: String
                    if let latest = failed[url] {
                        text = latest
                    } else {
                        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true,
                              let stored = try? String(contentsOf: url, encoding: .utf8) else { continue }
                        text = stored
                    }
                    result[number - 1, default: []].append(Draft(url: url, text: text))
                }
            }
            return result
        }
    }

    /// Waits for queued mirror writes to land; used when the process is about to disappear.
    func settle() {
        Self.ioQueue.sync {}
    }
}
