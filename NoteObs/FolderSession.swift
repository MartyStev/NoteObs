import Foundation

/// Coordinates read ordering and timeouts for one editor. A superseded request cannot change
/// either the notes or the connection status, even if it eventually fails or times out.
@MainActor
final class FolderSession {
    enum Outcome {
        case loaded([SlotRead])
        case stalled
        case superseded
    }

    private var latestRequest = 0
    private var lastApplied = 0
    var onLateAnswer: ((String) -> Void)?
    /// Folders with a read still parked in the kernel, and since when. A new read of the same folder
    /// would only park another thread next to it, so for a while the answer is "still stalled".
    private var parkedReads: [String: (since: Date, id: Int)] = [:]
    private let parkedReadRetryInterval: TimeInterval = 30
    /// How the folder is read. The regression checks swap it to stage a folder that answers late.
    var snapshotReader: @Sendable (NotesFileStore, Int) -> [SlotRead] = { store, count in
        store.loadSnapshot(count: count)
    }
    var slotFileCreator: @Sendable (NotesFileStore, Int) -> Void = { store, count in
        store.ensureSlotFiles(count: count)
    }
    /// A healthy synced folder answers in well under this. A folder the system is still asking
    /// about never answers at all, so waiting longer than this buys nothing but a frozen app.
    private let readTimeout: UInt64

    /// File I/O belongs on a GCD queue rather than the cooperative pool: a read parked inside an
    /// open() would otherwise take a worker thread with it for good, and the pool has few to spare.
    private static let ioQueue = DispatchQueue(
        label: "NoteObs.NotesIO",
        qos: .userInitiated,
        attributes: .concurrent
    )

    init(readTimeout: UInt64) {
        self.readTimeout = readTimeout
    }

    /// Starting another open invalidates the first, even if a slow provider returns much later.
    private var opening = UUID()

    func open(
        _ operation: @escaping @Sendable () throws -> OpenedFolder,
        completion: @escaping @MainActor (Result<OpenedFolder, Error>) async -> Void
    ) {
        let request = UUID()
        opening = request
        Self.ioQueue.async { [weak self] in
            let result = Result { try operation() }
            Task { @MainActor in
                guard let self, self.opening == request else { return }
                await completion(result)
            }
        }
    }

    func invalidate() {
        opening = UUID()
        lastApplied = latestRequest
    }

    func read(_ store: NotesFileStore, count: Int) async -> Outcome {
        let key = store.identity.canonical
        latestRequest += 1
        let request = latestRequest
        if let parked = parkedReads[key], Date().timeIntervalSince(parked.since) < parkedReadRetryInterval {
            return .stalled
        }
        let reader = snapshotReader
        let texts = await Self.readWithinDeadline(
            deadlineNanoseconds: readTimeout,
            onLateAnswer: { [weak self] in
                Task { @MainActor in
                    guard let self, self.parkedReads[key]?.id == request else { return }
                    self.parkedReads[key] = nil
                    self.onLateAnswer?(key)
                }
            },
            { reader(store, count) }
        )
        // A monitor event may have started another read without delivering anything yet.
        // Apply useful results in increasing order and let only the latest read close a folder.
        guard request > lastApplied else { return .superseded }
        if request < latestRequest, texts == nil || texts?.contains(.unreadable) == true ||
            texts?.contains(.folderUnavailable) == true {
            return .superseded
        }
        lastApplied = request
        guard let texts else {
            parkedReads[key] = (Date(), request)
            return .stalled
        }
        parkedReads[key] = nil
        return .loaded(texts)
    }

    func createMissingFiles(in store: NotesFileStore, count: Int) async {
        // Best effort, and bounded like a read: a provider that parks this must not keep the folder
        // from opening. A file still missing afterwards is created by its first write.
        let createFiles = slotFileCreator
        _ = await Self.readWithinDeadline(deadlineNanoseconds: readTimeout) {
            createFiles(store, count)
            return true
        }
    }

    /// Runs a blocking folder read where blocking belongs — a GCD queue, not the cooperative pool,
    /// which cannot spare a worker thread for good — and answers nil if it has not finished by the
    /// deadline. The read itself keeps running; if it does finish after all, `onLateAnswer` is told,
    /// and its result is otherwise never looked at again.
    static func readWithinDeadline<T: Sendable>(
        deadlineNanoseconds: UInt64,
        pollingIntervalNanoseconds: UInt64 = 25_000_000,
        onLateAnswer: (@Sendable () -> Void)? = nil,
        _ read: @escaping @Sendable () -> T
    ) async -> T? {
        let clock = ContinuousClock()
        let deadline = clock.now + .nanoseconds(deadlineNanoseconds)
        let interval = Duration.nanoseconds(pollingIntervalNanoseconds)
        let result = ReadResult<(value: T, finished: ContinuousClock.Instant)>()
        ioQueue.async {
            let value = read()
            if result.set((value, clock.now)) {
                onLateAnswer?()
            }
        }
        // A busy main actor can resume much later than the requested sleep.
        // Bound each poll by the actual deadline and judge the worker's finish time.
        while result.value == nil, clock.now < deadline {
            do {
                try await clock.sleep(until: min(deadline, clock.now + interval))
            } catch {
                break   // The caller is gone; stop waiting rather than spin through the deadline.
            }
        }
        guard let answer = result.abandon() else { return nil }
        guard answer.finished <= deadline else {
            // The worker published its result before we could mark the wait abandoned.
            onLateAnswer?()
            return nil
        }
        return answer.value
    }
}

/// A value handed over by whichever worker gets there first, read by whoever is still waiting.
/// The lock is the whole protocol: a blocked reader never writes, a finished one writes once.
final class ReadResult<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?
    private var abandoned = false

    /// Stores the value, first one wins. Answers whether the waiter had already given up on it.
    @discardableResult
    func set(_ value: Value) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stored == nil { stored = value }
        return abandoned
    }

    /// Stops waiting. Answers the value if it arrived in time after all; otherwise a later `set`
    /// learns that it came too late.
    func abandon() -> Value? {
        lock.lock()
        defer { lock.unlock() }
        if stored == nil { abandoned = true }
        return stored
    }

    var value: Value? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
