import AppKit
import Combine

@MainActor
final class WindowState: ObservableObject {
    @Published var isDetached: Bool = false
    @Published var isPinned: Bool = false
}

@MainActor
final class NotesViewModel: ObservableObject {
    @Published var selectedIndex: Int = 0
    @Published var slots: [NoteSlot]

    /// Text that is typed but not on disk yet. Shown as a non-blocking hint instead of an alert.
    @Published private(set) var isSaveFailing = false

    /// Slots whose last write failed and is being retried.
    private var failingSlots: Set<Int> = [] {
        didSet { isSaveFailing = !failingSlots.isEmpty }
    }

    /// Unwritten text a previous session left behind, waiting for the user to accept or drop it.
    @Published private(set) var recoveryOffers: [RecoveryOffer] = []
    private var offeredFiles: [Int: [URL]] = [:]

    var fileErrorHandler: (() -> Void)?
    /// Called when the folder stopped answering reads altogether, which is how a permission stall
    /// looks from the inside: the request simply never comes back.
    var folderStalledHandler: (() -> Void)?
    /// Called with the slot indices whose files exist but could not be read; the folder is not opened.
    var folderUnreadableHandler: (([Int]) -> Void)?
    /// Called when a folder that stalled finally answered the read that was given up on — typically
    /// macOS granting access — so the app can open it without the user having to ask again.
    var folderAnsweredHandler: (() -> Void)?

    /// Folders with a read still parked in the kernel, and since when. A new read of the same folder
    /// would only park another thread next to it, so for a while the answer is "still stalled".
    private var parkedReads: [String: Date] = [:]
    private let parkedReadRetryInterval: TimeInterval = 30
    /// A write this much past its debounce without an answer is shown as not saved yet.
    private let writeStallTimeout: UInt64
    private(set) var isFolderStalled = false
    private var fileStore: NotesFileStore?
    private var fileStoreToken = UUID()
    private var externalChangeMonitor: NotesExternalChangeMonitor?
    private var recovery: RecoveryStore

    /// Text known to be on disk, per slot. Lets us tell our own write echoing back through the
    /// file monitor from a genuine external edit, even when the disk lags behind the editor.
    private var syncedTexts: [String]

    /// One slot's write the folder still owes. Every slot has its own, so typing in one note can
    /// never cancel the write, or the retry, of another.
    private struct PendingSave {
        let text: String
        let generation: Int
        let attempt: Int
        /// When the write leaves its debounce; nil once it is going out without one.
        let firesAt: Date?
        let task: Task<Void, Never>
        /// Marks the slot as not saved when the write neither lands nor fails in good time.
        let watchdog: Task<Void, Never>

        func cancel() {
            task.cancel()
            watchdog.cancel()
        }
    }

    private var pendingSaves: [Int: PendingSave] = [:]
    /// Bumped by every scheduled write: a read that started before a keystroke is behind it.
    private var saveGeneration = 0
    /// Per slot, bumped by every keystroke and every confirmed write. A read whose slot moved on
    /// while it was out is behind for that slot, and only that slot.
    private var slotChanges: [Int]
    private var attachedPath: String?
    /// How the folder is read. The regression checks swap it to stage a folder that answers late.
    var snapshotReader: @Sendable (NotesFileStore, Int) -> [SlotRead] = { store, count in
        store.loadSnapshot(count: count)
    }
    var slotFileCreator: @Sendable (NotesFileStore, Int) -> Void = { store, count in
        store.ensureSlotFiles(count: count)
    }
    /// The folder the text in the slots belongs to: set only once that folder has actually been read.
    /// `attachedPath` says where we were pointed; this says whose notes we are holding.
    private var contentFolderKey: String?
    private let saveDebounce: UInt64 = 400_000_000
    private let retryDelays: [UInt64] = [1_000_000_000, 2_000_000_000, 5_000_000_000, 10_000_000_000, 15_000_000_000]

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

    /// The mirror tree is named here rather than handed in ready-made, so a caller that only wants
    /// its own throwaway copies — the regression checks do — never reaches the user's real one.
    /// Attaching a folder narrows this to the mirrors that folder owes.
    init(
        recoveryBase: URL = RecoveryStore.defaultDirectoryURL(),
        readTimeout: UInt64 = 5_000_000_000,
        writeStallTimeout: UInt64 = 5_000_000_000
    ) {
        self.readTimeout = readTimeout
        self.writeStallTimeout = writeStallTimeout
        let colors: [NSColor] = [
            NSColor.systemRed,
            NSColor.systemOrange,
            NSColor.systemYellow,
            NSColor.systemGreen,
            NSColor.systemTeal,
            NSColor.systemBlue,
            NSColor.systemPurple
        ]
        self.slots = colors.enumerated().map { index, color in
            NoteSlot(id: index, color: color, text: "")
        }
        self.syncedTexts = Array(repeating: "", count: colors.count)
        self.slotChanges = Array(repeating: 0, count: colors.count)
        self.recovery = RecoveryStore(baseDirectory: recoveryBase)
    }

    deinit {
        externalChangeMonitor?.stop()
    }

    func select(index: Int) {
        guard slots.indices.contains(index), index != selectedIndex else { return }
        flushPendingSave()
        selectedIndex = index
    }

    func moveSelection(delta: Int) {
        let count = slots.count
        guard count > 0 else { return }
        let next = (selectedIndex + delta + count) % count
        guard next != selectedIndex else { return }
        flushPendingSave()
        selectedIndex = next
    }

    func updateText(_ text: String) {
        guard slots.indices.contains(selectedIndex) else { return }
        let index = selectedIndex
        slots[index].text = text
        // Typing into a note whose write keeps failing must not turn the backoff into a retry per
        // keystroke: the next attempt waits at least as long as the one it replaces.
        let attempt = failingSlots.contains(index) ? (pendingSaves[index]?.attempt ?? 0) : 0
        let backoff = attempt > 0 ? retryDelays[min(attempt - 1, retryDelays.count - 1)] : 0
        scheduleSave(text: text, index: index, delay: max(saveDebounce, backoff), attempt: attempt)
    }

    private func scheduleSave(text: String, index: Int, delay: UInt64, attempt: Int = 0, replacing drafts: [URL] = []) {
        // Mirror before anything else: if no folder currently holds this text — suspended after an
        // error, or wedged behind a permission that never arrived — the typed note still has to
        // survive the process quitting.
        if fileStore != nil || attachedPath != nil {
            recovery.mirror(text: text, index: index, replacing: drafts)
        }
        slotChanges[index] += 1
        guard let fileStore else { return }
        pendingSaves[index]?.cancel()
        saveGeneration += 1
        let generation = saveGeneration
        let expectedToken = fileStoreToken

        let task = Task { [weak self] in
            do {
                if delay > 0 {
                    try await Task.sleep(nanoseconds: delay)
                }
                try Task.checkCancellation()
                try await fileStore.save(text: text, index: index)
                guard let self, self.isCurrent(index: index, generation: generation, token: expectedToken) else { return }
                self.syncedTexts[index] = text
                self.pendingSaves[index] = nil
                self.failingSlots.remove(index)
                self.slotChanges[index] += 1
                self.recovery.discard(index: index)
            } catch is CancellationError {
                // Superseded by newer text for this slot, which carries its own write.
            } catch let error {
                let storeError = (error as? NotesFileStoreError) ?? .writeFailed
                self?.handleSaveFailure(storeError, text: text, index: index, generation: generation, token: expectedToken)
            }
        }
        // A parked write never fails, so without this the note would look saved while the text
        // exists only in the mirror.
        let watchdogDelay = delay + writeStallTimeout
        let watchdog = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: watchdogDelay)) != nil,
                  let self, self.isCurrent(index: index, generation: generation, token: expectedToken) else { return }
            self.failingSlots.insert(index)
        }
        pendingSaves[index] = PendingSave(
            text: text,
            generation: generation,
            attempt: attempt,
            firesAt: delay > 0 ? Date().addingTimeInterval(TimeInterval(delay) / 1_000_000_000) : nil,
            task: task,
            watchdog: watchdog
        )
    }

    /// Whether a finished write still speaks for its slot: nothing newer was typed there, and the
    /// folder it went to is still the one in use.
    private func isCurrent(index: Int, generation: Int, token: UUID) -> Bool {
        fileStoreToken == token && pendingSaves[index]?.generation == generation
    }

    /// Keeps the typed text queued and retries it, so a busy or briefly unavailable synced
    /// folder cannot discard what the user has just written.
    private func handleSaveFailure(
        _ error: NotesFileStoreError,
        text: String,
        index: Int,
        generation: Int,
        token: UUID
    ) {
        guard isCurrent(index: index, generation: generation, token: token),
              let attempt = pendingSaves[index]?.attempt else { return }

        if error == .slotUnreadable {
            // The note went unreadable after the folder was read. Same as finding it at open time:
            // stop writing, keep the text in the mirror, and let the folder's content win later.
            closeFolderOverUnreadableSlots([index])
            return
        }
        if error.isFatal {
            fileErrorHandler?()
            return
        }

        failingSlots.insert(index)
        let delay = retryDelays[min(attempt, retryDelays.count - 1)]
        scheduleSave(text: text, index: index, delay: delay, attempt: attempt + 1)
    }

    /// Writes every slot still waiting out its debounce, e.g. before switching slots. A write already
    /// on its way is left alone — sending it again would only queue a duplicate behind it — and a
    /// slot backing off after a failure keeps its schedule rather than hammering a struggling folder.
    private func flushPendingSave() {
        let now = Date()
        for (index, pending) in pendingSaves where pending.attempt == 0 {
            guard let firesAt = pending.firesAt, firesAt > now else { continue }
            scheduleSave(text: pending.text, index: index, delay: 0)
        }
    }

    private func closeFolderOverUnreadableSlots(_ indices: [Int]) {
        contentFolderKey = nil
        suspendFileStore()
        folderUnreadableHandler?(indices)
    }

    /// Attaches a notes folder. When this is the folder a previous session was suspended on,
    /// the text kept in memory wins: the folder went away while it owed us a write.
    ///
    /// Text a dead session left unwritten is surfaced as a recovery offer instead of being applied
    /// or discarded silently.
    func attachFileStore(_ store: NotesFileStore) async {
        let folderKey = NotesFolderIdentity.key(for: store.folderURL.path)
        // "Resuming" means the text in the slots was read from, or written to, this very folder, and
        // the folder was only suspended, not detached. Being pointed at it once is not enough: a read
        // that never answered leaves the previous folder's notes in the slots, and treating those as
        // owed to this folder would write them into it. A detach forgets the claim, so the folder's
        // own content wins when it comes back.
        let resuming = contentFolderKey == folderKey && attachedPath == folderKey
        if attachedPath != folderKey {
            // Even a folder that never answered can own typed text. Clear it before switching
            // mirror scopes. A retry of that same folder keeps its active draft.
            for index in slots.indices { slots[index].text = "" }
            syncedTexts = Array(repeating: "", count: slots.count)
            contentFolderKey = nil
            recovery = recovery.scoped(to: store.folderURL.path)
        }
        let token = UUID()
        fileStoreToken = token
        // No folder takes writes until this one has been read: a keystroke made meanwhile lands in
        // the mirror only, and the comparison below decides whether it is owed to the folder. The
        // previous folder's handle goes too, so nothing typed now can reach it.
        fileStore = nil
        externalChangeMonitor?.stop()
        externalChangeMonitor = nil
        attachedPath = folderKey
        cancelPendingSaves()
        failingSlots = []
        isFolderStalled = false
        offeredFiles = [:]
        var offers: [RecoveryOffer] = []
        recoveryOffers = offers

        let snapshot = await readSnapshot(of: store)
        guard fileStoreToken == token else { return }
        guard case .loaded(let diskTexts) = snapshot else {
            // The folder is not answering. Say so and keep the text we hold instead of starting up
            // as an empty, unreachable note.
            isFolderStalled = true
            suspendFileStore()
            folderStalledHandler?()
            return
        }
        let unreadable = diskTexts.indices.filter { diskTexts[$0] == .unreadable }
        guard unreadable.isEmpty else {
            // A file that exists but will not read is not an empty note. Opening the folder anyway
            // would blank the slot and let the first keystroke replace the real content, so the
            // folder stays closed and typing goes to the mirror only.
            suspendFileStore()
            folderUnreadableHandler?(unreadable)
            return
        }
        let slotCount = slots.count
        // Best effort, and bounded like a read: a provider that parks this must not keep the folder
        // from opening. A file still missing afterwards is created by its first write.
        let createFiles = slotFileCreator
        _ = await Self.readWithinDeadline(deadlineNanoseconds: readTimeout) {
            createFiles(store, slotCount)
            return true
        }
        guard fileStoreToken == token else { return }

        // All suspension points are behind us. Until now typing could only write a mirror.
        // Freeze the files we are about to offer so subsequent edits have their own destination.
        let draftsBySlot = recovery.drafts()
        recovery.beginNewSession()
        fileStore = store
        contentFolderKey = folderKey
        // What this session last confirmed on disk, per slot, before the loop rewrites it.
        let confirmedTexts = syncedTexts
        for index in slots.indices {
            let localText = slots[index].text
            let diskText = diskTexts[index].text
            let drafts = draftsBySlot[index] ?? []
            recovery.discard(files: drafts.filter { $0.text == diskText }.map(\.url))
            let unresolved = drafts.filter { $0.text != diskText }

            // Local text the folder still owes is newer than the snapshot just read: the same folder
            // went away owing a write, or the text was typed before this folder was ever read and the
            // slot on disk is empty. Typing into a slot whose real content had not loaded yet is not
            // an edit of that content, so a non-empty note on disk is offered back, never replaced.
            let diskHasNote = !(diskText ?? "").isEmpty
            let typedBeforeRead = !diskHasNote && unresolved.contains { $0.text == localText }
            // Resuming only pushes what the folder was never given. A note that was written and not
            // touched since is clean: if the disk differs now, someone else changed it, and that wins.
            let owedOnResume = resuming && localText != confirmedTexts[index]
            // A note the user emptied is owed too: requiring text here would bring the old content back.
            if localText != diskText, unresolved.allSatisfy({ $0.text == localText }),
               owedOnResume || (typedBeforeRead && !localText.isEmpty) {
                // Written through the folder's write queue like any other save: a write parked by
                // the provider must not freeze the app, and must not be overtaken by an older one.
                syncedTexts[index] = diskText ?? ""
                scheduleSave(text: localText, index: index, delay: 0, replacing: unresolved.map(\.url))
                continue
            }

            slots[index].text = diskText ?? ""
            syncedTexts[index] = diskText ?? ""

            if !unresolved.isEmpty {
                offeredFiles[index] = unresolved.map(\.url)
                var seen = Set<String>()
                for draft in unresolved where seen.insert(draft.text).inserted {
                    offers.append(RecoveryOffer(index: index, text: draft.text))
                }
            }
        }
        recoveryOffers = offers

        externalChangeMonitor?.stop()
        let expectedToken = fileStoreToken
        externalChangeMonitor = NotesExternalChangeMonitor(
            directoryURL: store.directoryURL,
            fileURLs: store.fileURLs(count: slots.count)
        ) { [weak self] in
            Task { @MainActor in
                guard let self, self.fileStoreToken == expectedToken else { return }
                await self.refreshFromDisk()
            }
        }
        externalChangeMonitor?.start()
    }

    /// Puts unwritten text back into the note and into the folder.
    func acceptRecovery(_ offer: RecoveryOffer) {
        guard recoveryOffers.contains(offer), let files = offeredFiles.removeValue(forKey: offer.index) else { return }
        recoveryOffers.removeAll { $0.index == offer.index }
        slots[offer.index].text = offer.text
        scheduleSave(text: offer.text, index: offer.index, delay: 0, replacing: files)
    }

    /// Drops unwritten text in favour of what the folder holds.
    func declineRecovery(_ offer: RecoveryOffer) {
        guard recoveryOffers.contains(offer), let files = offeredFiles.removeValue(forKey: offer.index) else { return }
        recoveryOffers.removeAll { $0.index == offer.index }
        recovery.discard(files: files)
    }

    /// Stops using the folder after a fatal error, keeping typed text for the next attempt.
    func suspendFileStore() {
        cancelPendingSaves()
        saveGeneration += 1
        fileStoreToken = UUID()
        fileStore = nil
        externalChangeMonitor?.stop()
        externalChangeMonitor = nil
    }

    /// Forgets the folder for good: on an explicit folder change the in-memory state is stale.
    func detachFileStore() {
        suspendFileStore()
        attachedPath = nil
        contentFolderKey = nil
        isFolderStalled = false
        syncedTexts = Array(repeating: "", count: slots.count)
        failingSlots = []
        offeredFiles = [:]
        recoveryOffers = []
    }

    /// Waits for the writes scheduled so far, including a pending debounce. A retry scheduled by a
    /// failure along the way is not waited for.
    func flushPendingSaves() async {
        for task in pendingSaves.values.map(\.task) {
            await task.value
        }
    }

    /// Writes queued text without waiting for the debounce, used when the app is terminating.
    ///
    /// The writes go through the folder's write queue, behind anything already on it, and the wait is
    /// bounded: a folder that does not answer must not keep the app from quitting. Whatever has not
    /// landed by then stays in the mirror, and the next launch offers it back.
    func flushPendingSaveSynchronously(timeout: TimeInterval = 2) {
        let pending = pendingSaves.mapValues(\.text)
        cancelPendingSaves()
        saveGeneration += 1
        guard let fileStore, !pending.isEmpty else { return }
        for index in fileStore.saveBeforeExit(pending, timeout: timeout) {
            syncedTexts[index] = pending[index] ?? syncedTexts[index]
            recovery.discard(index: index)
        }
    }

    private func cancelPendingSaves() {
        for pending in pendingSaves.values {
            pending.cancel()
        }
        pendingSaves = [:]
    }

    /// Reads the folder off the main actor: on a synced drive a healthy read of seven files can
    /// still block for hundreds of milliseconds while the provider is catching up.
    func refreshFromDisk() async {
        guard let fileStore, !isFolderStalled else { return }
        let expectedToken = fileStoreToken
        let changesBefore = slotChanges
        let outcome = await readSnapshot(of: fileStore)
        guard fileStoreToken == expectedToken else { return }
        guard case .loaded(let texts) = outcome else {
            isFolderStalled = true
            suspendFileStore()
            folderStalledHandler?()
            return
        }
        let unreadable = texts.indices.filter { texts[$0] == .unreadable }
        guard unreadable.isEmpty else {
            // A note went unreadable under an open folder. The next save to it would replace whatever
            // it now holds, so writing stops before any keystroke can. The text we hold is no longer
            // known to match the folder: on reopening, the folder's content wins and anything still
            // owed is offered back rather than written over it.
            closeFolderOverUnreadableSlots(unreadable)
            return
        }
        // A slot that saw a keystroke, or one of our writes landing, while we were reading is behind
        // in this snapshot: applying it would put older text back. The other slots are current, and
        // dropping them too would miss an external edit until the next file event.
        let settled = Set(slots.indices.filter { slotChanges[$0] == changesBefore[$0] })
        applyDiskSnapshot(texts, to: settled)
    }

    /// Lands every queued mirror. Called before the synchronous write on termination: that write
    /// can stall forever on an unreachable folder, and the text has to be safe before it does.
    func settleRecoveryForTermination() {
        recovery.settle()
    }

    private enum FolderRead: Sendable {
        case loaded([SlotRead])
        case stalled
    }

    /// Reads the folder, giving up on it once waiting longer says more than the read can.
    ///
    /// A folder macOS is still asking the user about never answers: the open() call sits in the
    /// kernel for as long as the process lives. Abandoning the read is what keeps the app usable;
    /// the parked thread goes away with the process, and the answer it eventually brings back is
    /// dropped by the token guard at the call site.
    private func readSnapshot(of store: NotesFileStore) async -> FolderRead {
        let folderKey = NotesFolderIdentity.key(for: store.folderURL.path)
        if let since = parkedReads[folderKey], Date().timeIntervalSince(since) < parkedReadRetryInterval {
            return .stalled
        }
        let count = slots.count
        let reader = snapshotReader
        let texts = await Self.readWithinDeadline(
            deadlineNanoseconds: readTimeout,
            onLateAnswer: { [weak self] in
                Task { @MainActor in self?.folderAnsweredLate(folderKey) }
            },
            { reader(store, count) }
        )
        guard let texts else {
            parkedReads[folderKey] = Date()
            return .stalled
        }
        return .loaded(texts)
    }

    /// The read given up on has come back: the folder answers now. Opening it again is only right
    /// while it is still the folder in use and still waiting for exactly this.
    private func folderAnsweredLate(_ folderKey: String) {
        parkedReads[folderKey] = nil
        guard isFolderStalled, attachedPath == folderKey else { return }
        folderAnsweredHandler?()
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
        let result = ReadResult<T>()
        ioQueue.async {
            if result.set(read()) {
                onLateAnswer?()
            }
        }
        var waited: UInt64 = 0
        while waited < deadlineNanoseconds {
            if let value = result.value { return value }
            do {
                try await Task.sleep(nanoseconds: pollingIntervalNanoseconds)
            } catch {
                break   // The caller is gone; stop waiting rather than spin through the deadline.
            }
            waited += pollingIntervalNanoseconds
        }
        return result.abandon()
    }

    private func applyDiskSnapshot(_ reads: [SlotRead], to indices: Set<Int>) {
        for index in slots.indices where indices.contains(index) {
            // Missing and unreadable files are left alone: neither is evidence the note changed.
            guard let diskText = reads[index].text else { continue }
            // Our own write coming back through the file monitor.
            if diskText == syncedTexts[index] { continue }
            // Unsaved local typing is authoritative; the disk copy is behind, not ahead.
            if slots[index].text != syncedTexts[index] { continue }
            // Never blank a note over a transient or half-synced read.
            if diskText.isEmpty, !syncedTexts[index].isEmpty { continue }

            syncedTexts[index] = diskText
            slots[index].text = diskText
        }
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
