import Foundation
import os

/// Runs slot writes one after another on a queue of their own. A write that a stalled provider
/// parks inside the kernel holds this queue, never a thread of the cooperative pool, and writes
/// land in the order they were asked for, so an older text can never overtake a newer one.
public final class FileWriteQueue: Sendable {
    private let queue = DispatchQueue(label: "NoteObs.FileWrites", qos: .userInitiated)

    public init() {}

    private static let lock = NSLock()
    nonisolated(unsafe) private static var byFolder: [String: FileWriteQueue] = [:]

    /// One queue per folder, shared by every store opened on it: reopening a folder must not let a
    /// new store's write race an old store's write to the same file. Guarded by `lock`.
    static func shared(for folderURL: URL) -> FileWriteQueue {
        shared(key: NotesFolderIdentity.key(for: folderURL.path))
    }

    static func shared(key: String) -> FileWriteQueue {
        lock.lock()
        defer { lock.unlock() }
        if let existing = byFolder[key] { return existing }
        let created = FileWriteQueue()
        byFolder[key] = created
        return created
    }

    /// Runs `work` behind everything already queued and waits at most `timeout` for it. Answers
    /// false when the queue did not get there in time; the work still runs whenever it does.
    func performAndWait(timeout: TimeInterval, _ work: @escaping @Sendable () -> Void) -> Bool {
        let done = DispatchSemaphore(value: 0)
        queue.async {
            work()
            done.signal()
        }
        return done.wait(timeout: .now() + timeout) == .success
    }

    /// Stays on the caller's executor up to the moment the work is queued, so two writes asked for
    /// from the main actor are queued in the order they were asked for.
    nonisolated(nonsending)
    public func perform(_ work: @escaping @Sendable () throws -> Void) async throws {
        // Dispatch does not inherit Task cancellation. Claim the work once, immediately
        // before starting I/O. A write already running must finish and advance its baseline.
        let waiting = OSAllocatedUnfairLock<(@Sendable () throws -> Void)?>(initialState: work)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async {
                    let operation = waiting.withLock { pending in
                        defer { pending = nil }
                        return pending
                    }
                    guard let operation else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    continuation.resume(with: Result { try operation() })
                }
            }
        } onCancel: {
            waiting.withLock { $0 = nil }
        }
    }
}

/// What one slot file held when the folder was read.
public enum SlotRead: Sendable, Equatable {
    case folderUnavailable
    case missing
    case text(String)
    /// The file exists but its content could not be read: not valid UTF-8, or a provider that has not
    /// delivered it yet.
    case unreadable

    var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}

struct NoteConflict: Error, Identifiable, Sendable {
    let id = UUID()
    let disk: String
    var missing = false

    func matches(_ read: SlotRead) -> Bool {
        if missing { return read == .missing }
        return read.text?.utf8.elementsEqual(disk.utf8) == true
    }
}

/// Shared by successive generations of one pending edit. Only the folder's serial write
/// queue reads or advances the baseline, including when an already queued task was cancelled.
final class WriteBaseline: @unchecked Sendable {
    fileprivate var text: String
    fileprivate var blockedByDirectory = false
    fileprivate let history: NoteHistory

    init(text: String, history: NoteHistory) {
        self.text = text
        self.history = history
    }
}

public struct NotesFileStore: Sendable {
    public let folderURL: URL
    public let directoryURL: URL
    private let device: dev_t
    private let inode: ino_t
    let identity: NotesFolderIdentity
    private let writeQueue: FileWriteQueue
    private let securityScope: SecurityScope

    /// Opens a folder for use. Pass a bookmark-resolved URL together with `securingAccess` so the
    /// grant the bookmark carries stays alive for as long as any copy of this store is around.
    public init(url: URL, securingAccess: Bool = false, writeQueue: FileWriteQueue? = nil) throws {
        let fileManager = FileManager.default
        let scope = SecurityScope(url: url, securingAccess: securingAccess)

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw NotesFileStoreError.folderMissing
        }
        guard isDirectory.boolValue else {
            throw NotesFileStoreError.notDirectory
        }
        guard fileManager.isReadableFile(atPath: url.path) else {
            throw NotesFileStoreError.notReadable
        }
        guard fileManager.isWritableFile(atPath: url.path) else {
            throw NotesFileStoreError.notWritable
        }
        self.folderURL = url
        self.securityScope = scope
        let identity = NotesFolderIdentity(path: url.path)
        self.identity = identity
        // Pin file URLs to the resolved target. Also check the selected spelling so
        // re-pointing a shortcut stops the session instead of silently following it.
        self.directoryURL = URL(fileURLWithPath: identity.canonical, isDirectory: true)
        var metadata = stat()
        guard stat(identity.canonical, &metadata) == 0 else { throw NotesFileStoreError.folderMissing }
        device = metadata.st_dev
        inode = metadata.st_ino
        self.writeQueue = writeQueue ?? FileWriteQueue.shared(key: identity.canonical)
        guard isOriginalFolder else { throw NotesFileStoreError.folderMissing }
    }

    public init(path: String, writeQueue: FileWriteQueue? = nil) throws {
        try self.init(url: URL(fileURLWithPath: path, isDirectory: true), writeQueue: writeQueue)
    }

    private var isOriginalFolder: Bool {
        func matches(_ path: String) -> Bool {
            var info = stat()
            return stat(path, &info) == 0 && info.st_dev == device && info.st_ino == inode
        }
        return matches(identity.canonical) && (identity.raw == identity.canonical || matches(identity.raw))
    }

    public func loadSnapshot(count: Int) -> [SlotRead] {
        guard isOriginalFolder else { return Array(repeating: .folderUnavailable, count: count) }
        let snapshot = (0..<count).map { readSlot(at: fileURL(for: $0)) }
        return isOriginalFolder ? snapshot : Array(repeating: .folderUnavailable, count: count)
    }

    /// A file that is there but cannot be read is not an empty note: treating it as one would show a
    /// blank slot and let the next keystroke replace the real content on disk.
    private func readSlot(at url: URL) -> SlotRead {
        if let text = try? String(contentsOf: url, encoding: .utf8) {
            return .text(text)
        }
        // fileExists also returns false for access errors. Only a confirmed absence allows a new
        // file. A directory cannot be replaced by an atomic write and keeps the normal retry path.
        var metadata = stat()
        if lstat(url.path, &metadata) != 0 {
            return errno == ENOENT ? .missing : .unreadable
        }
        return (metadata.st_mode & S_IFMT) == S_IFDIR ? .missing : .unreadable
    }

    /// Creates any slot file that is still missing. Best effort: a synced folder may be busy,
    /// and a missing file is handled by the writer anyway.
    ///
    /// Each file is created exclusively, never written: this call can be abandoned at its deadline and
    /// wake up much later, by which time the user's first write may have created the file. An
    /// exclusive create then simply fails, where a write would have blanked that note.
    public func ensureSlotFiles(count: Int) {
        for index in 0..<count {
            guard isOriginalFolder else { return }
            let descriptor = open(fileURL(for: index).path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if descriptor >= 0 {
                close(descriptor)
            }
        }
    }

    public func fileURLs(count: Int) -> [URL] {
        (0..<count).map(fileURL(for:))
    }

    nonisolated(nonsending)
    public func save(text: String, index: Int) async throws {
        try await save(text: text, index: index, baseline: nil)
    }

    nonisolated(nonsending)
    func save(text: String, index: Int, baseline: WriteBaseline?) async throws {
        let store = self
        try await writeQueue.perform {
            try store.saveSynchronously(text: text, index: index, baseline: baseline)
        }
    }

    /// Writes several slots before the process ends, behind any write already queued for the folder,
    /// waiting at most `timeout`. Answers the slots confirmed written.
    func saveBeforeExit(_ texts: [Int: String], baselines: [Int: WriteBaseline] = [:], timeout: TimeInterval) -> [Int] {
        let store = self
        let written = ReadResult<[Int]>()
        let finished = writeQueue.performAndWait(timeout: timeout) {
            written.set(texts.compactMap { index, text in
                (try? store.saveSynchronously(text: text, index: index, baseline: baselines[index])) == nil ? nil : index
            })
        }
        return finished ? (written.value ?? []) : []
    }

    /// The write itself, on whatever thread calls it. The app goes through `save`, which keeps it
    /// off the main actor and the cooperative pool; termination calls this under a deadline.
    public func saveSynchronously(text: String, index: Int) throws {
        try saveSynchronously(text: text, index: index, baseline: nil)
    }

    private func saveSynchronously(text: String, index: Int, baseline: WriteBaseline?) throws {
        let url = fileURL(for: index)
        let data = Data(text.utf8)
        func checkedRead() throws -> String? {
            guard isOriginalFolder else { throw NotesFileStoreError.folderMissing }
            let read = readSlot(at: url)
            guard read != .unreadable else { throw NotesFileStoreError.slotUnreadable }
            if let baseline, read == .missing, !baseline.text.isEmpty {
                var info = stat()
                if lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR {
                    baseline.blockedByDirectory = true
                    throw NotesFileStoreError.writeFailed
                }
                if !baseline.blockedByDirectory { throw NoteConflict(disk: "", missing: true) }
            }
            if let baseline, let disk = read.text,
               !disk.utf8.elementsEqual(text.utf8), !disk.utf8.elementsEqual(baseline.text.utf8) {
                throw NoteConflict(disk: disk)
            }
            return read.text
        }

        let disk = try checkedRead()
        if let baseline {
            if !baseline.text.utf8.elementsEqual(text.utf8) {
                try baseline.history.archiveBeforeWrite(baseline.text, index: index)
            }
            if let disk, disk.utf8.elementsEqual(text.utf8) {
                baseline.text = text
                return
            }
            // Archiving can take time. Revalidate after it, just before the atomic replacement.
            if let current = try checkedRead(), current.utf8.elementsEqual(text.utf8) {
                baseline.text = text
                return
            }
        }
        guard isOriginalFolder else { throw NotesFileStoreError.folderMissing }
        do {
            try data.write(to: url, options: .atomic)
            baseline?.text = text
        } catch {
            throw classificationOfWriteFailure()
        }
    }

    /// A failed write only means the folder is gone when the folder really is gone; otherwise
    /// it is a transient provider hiccup that the caller should retry instead of dropping notes.
    private func classificationOfWriteFailure() -> NotesFileStoreError {
        var isDirectory: ObjCBool = false
        let path = folderURL.path
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue,
              FileManager.default.isWritableFile(atPath: path) else {
            return .folderMissing
        }
        return .writeFailed
    }

    public func fileURL(for index: Int) -> URL {
        directoryURL.appendingPathComponent("slot\(index + 1).md")
    }
}
