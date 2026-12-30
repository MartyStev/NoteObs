import AppKit
import Combine

@MainActor
final class WindowState: ObservableObject {
    @Published var isDetached: Bool = false
    @Published var isPinned: Bool = false
}

@MainActor
final class NotesViewModel: ObservableObject {
    @Published private(set) var selectedIndex: Int = 0
    @Published private(set) var search: NoteSearch?
    @Published private(set) var focusRevision = 0
    private(set) var searchTask: Task<Void, Never>?
    private let cursors: CursorPositions
    private(set) var editorSession = UUID()
    @Published var slots: [NoteSlot]

    @Published private var failingSlots: Set<Int> = []
    var isSaveFailing: Bool { !failingSlots.isEmpty }

    enum SaveState: String {
        case saved = "Сохранено в папке"
        case pending = "Сохранение…"
        case delayed = "Запись задерживается"
        case conflict = "Конфликт версий"
        case offline = "Нет доступа к папке"
        case recovery = "Есть невосстановленный черновик"
    }

    func saveState(for index: Int) -> SaveState {
        if conflicts[index] != nil { return .conflict }
        guard let saves else { return .offline }
        if failingSlots.contains(index) { return .delayed }
        if saves.isPending(index) { return .pending }
        if recoveryOffers.contains(where: { $0.index == index }) { return .recovery }
        return .saved
    }

    @Published private(set) var conflicts: [Int: NoteConflict] = [:]
    @Published private(set) var versionSession: UUID?
    @Published private(set) var historyRevision: [Int: Int] = [:]
    @Published private(set) var historyFailures: Set<Int> = []
    @Published private(set) var hasMemoryDrafts = false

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

    let folderSession: FolderSession
    /// A write this much past its debounce without an answer is shown as not saved yet.
    private let writeStallTimeout: UInt64
    private(set) var isFolderStalled = false
    private var saves: SaveCoordinator?
    private var fileStoreToken = UUID()
    private var externalChangeMonitor: NotesExternalChangeMonitor?
    private var recovery: RecoveryStore

    /// Text known to be on disk, per slot. Lets us tell our own write echoing back through the
    /// file monitor from a genuine external edit, even when the disk lags behind the editor.
    private var syncedTexts: [String]

    /// Per slot, bumped by every keystroke and every confirmed write. A read whose slot moved on
    /// while it was out is behind for that slot, and only that slot.
    private var slotChanges: [Int]
    private var attachedPath: String?
    /// The folder the text in the slots belongs to: set only once that folder has actually been read.
    /// `attachedPath` says where we were pointed; this says whose notes we are holding.
    private var contentFolderKey: String?
    /// The mirror tree is named here rather than handed in ready-made, so a caller that only wants
    /// its own throwaway copies — the regression checks do — never reaches the user's real one.
    /// Attaching a folder narrows this to the mirrors that folder owes.
    init(
        cursorPreferences: SettingsStore? = nil,
        recoveryBase: URL = RecoveryStore.defaultDirectoryURL(),
        readTimeout: UInt64 = 5_000_000_000,
        writeStallTimeout: UInt64 = 5_000_000_000
    ) {
        self.cursors = CursorPositions(preferences: cursorPreferences)
        self.folderSession = FolderSession(readTimeout: readTimeout)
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
        recovery.onMemoryChange = { [weak self] in
            guard let self else { return }
            self.hasMemoryDrafts = self.recovery.hasMemoryDrafts
        }
        folderSession.onLateAnswer = { [weak self] key in
            guard let self, self.isFolderStalled, self.attachedPath == key else { return }
            self.folderAnsweredHandler?()
        }
    }

    deinit {
        searchTask?.cancel()
        externalChangeMonitor?.stop()
    }

    var exportSnapshot: NoteExport? {
        guard let contentFolderKey, contentFolderKey == attachedPath, recoveryOffers.isEmpty else { return nil }
        return NoteExport(texts: slots.map(\.text), conflicts: conflicts)
    }

    func select(index: Int) {
        guard slots.indices.contains(index) else { return }
        closeSearch()
        switchSlot(to: index)
    }

    private func switchSlot(to index: Int) {
        guard index != selectedIndex else { return }
        cursors.persist()
        saves?.flushDebounces()
        selectedIndex = index
    }

    func moveSelection(delta: Int) {
        let count = slots.count
        guard count > 0 else { return }
        select(index: (selectedIndex + delta + count) % count)
    }

    func rememberCursor(_ location: Int, slot: Int, session: UUID) {
        guard session == editorSession, slot == selectedIndex, search == nil else { return }
        cursors.remember(location, slot: slot)
    }

    func editorSelection() -> NSRange {
        if let match = search?.current, match.slot == selectedIndex { return match.range }
        return cursors.insertionPoint(slot: selectedIndex, text: slots[selectedIndex].text)
    }

    func requestFocus() { focusRevision &+= 1 }

    func showSearch() {
        if search == nil { search = NoteSearch() }
        requestFocus()
    }

    func closeSearch() {
        guard let search else { return }
        searchTask?.cancel()
        searchTask = nil
        if let match = search.current {
            cursors.remember(match.range.location, slot: match.slot)
        }
        self.search = nil
        requestFocus()
    }

    func updateSearch(_ query: String) {
        guard search != nil else { return }
        searchTask?.cancel()
        search = NoteSearch(query: query)
        guard !query.isEmpty else {
            searchTask = nil
            return
        }
        let texts = slots.map(\.text)
        searchTask = Task { [weak self] in
            let matches = await NoteSearch.find(query, in: texts)
            guard !Task.isCancelled, let self else { return }
            let result = NoteSearch(query: query, matches: matches, startingAt: self.selectedIndex)
            self.searchTask = nil
            self.search = result
            if let match = result.current { self.switchSlot(to: match.slot) }
        }
    }

    func stepSearch(backwards: Bool) {
        guard var result = search, !result.matches.isEmpty else { return }
        result.step(backwards: backwards)
        search = result
        if let match = result.current { switchSlot(to: match.slot) }
    }

    func updateText(_ text: String) {
        guard slots.indices.contains(selectedIndex) else { return }
        closeSearch()
        let index = selectedIndex
        slots[index].text = text
        scheduleSave(text: text, index: index)
    }

    private func scheduleSave(text: String, index: Int, immediately: Bool = false, replacing drafts: [URL] = []) {
        guard attachedPath != nil else { return }
        recovery.mirror(text: text, index: index, replacing: drafts)
        slotChanges[index] += 1
        guard conflicts[index] == nil else { return }
        saves?.enqueue(text, index: index, expected: syncedTexts[index], immediately: immediately)
    }

    private func enableWrites(to store: NotesFileStore) {
        let coordinator = SaveCoordinator(store: store, history: NoteHistory(recovery: recovery),
                                          stallTimeout: writeStallTimeout)
        coordinator.onArchiveFailure = { [weak self] index in self?.historyFailures.insert(index) }
        coordinator.onConflict = { [weak self] index, conflict in
            guard let self else { return }
            self.archiveObserved(self.syncedTexts[index], index: index)
            self.conflicts[index] = conflict
            self.slotChanges[index] += 1
        }
        coordinator.onConfirmed = { [weak self] index, text in
            guard let self else { return }
            self.syncedTexts[index] = text
            self.slotChanges[index] += 1
            self.recovery.discard(index: index)
            self.historyFailures.remove(index)
            self.historyRevision[index, default: 0] &+= 1
        }
        coordinator.onFailureState = { [weak self] failing in self?.failingSlots = failing }
        coordinator.onFolderError = { [weak self] index, error in
            if error == .slotUnreadable {
                self?.closeFolderOverUnreadableSlots([index])
            } else {
                self?.fileErrorHandler?()
            }
        }
        saves = coordinator
        versionSession = fileStoreToken
    }

    private func archiveObserved(_ text: String, index: Int) {
        saves?.history.archive(text, index: index) { [weak self, fileStoreToken] success in
            guard let self, self.fileStoreToken == fileStoreToken else { return }
            if !success { self.historyFailures.insert(index) }
            self.historyRevision[index, default: 0] &+= 1
        }
    }

    func versions(index: Int, session: UUID) async throws -> [NoteVersion] {
        guard session == versionSession, let saves else { throw CancellationError() }
        let versions = try await saves.history.versions(index: index)
        guard session == versionSession else { throw CancellationError() }
        return versions
    }

    func canRestore(index: Int, session: UUID) -> Bool {
        slots.indices.contains(index) && session == versionSession && conflicts[index] == nil && saves?.isPending(index) == false
            && offeredFiles[index] == nil
    }

    struct Replacement {
        let original: String
        let text: String
    }

    /// Check the entire selection on the main actor before changing any editor. Folder writes
    /// still run separately, each with its usual history, recovery and last-moment disk check.
    func canRestore(_ choices: [Int: Replacement], session: UUID) -> Bool {
        !choices.isEmpty && choices.allSatisfy { index, choice in
            canRestore(index: index, session: session)
                && slots[index].text.utf8.elementsEqual(choice.original.utf8)
                && !choice.original.utf8.elementsEqual(choice.text.utf8)
        }
    }

    @discardableResult
    func restore(_ choices: [Int: Replacement], session: UUID) -> Bool {
        guard canRestore(choices, session: session) else { return false }
        for (index, choice) in choices {
            slots[index].text = choice.text
            scheduleSave(text: choice.text, index: index, immediately: true)
        }
        if let search { updateSearch(search.query) }
        return true
    }

    @discardableResult
    func restore(_ version: NoteVersion, index: Int, session: UUID) -> Bool {
        guard slots.indices.contains(index) else { return false }
        return restore([index: Replacement(original: slots[index].text, text: version.text)], session: session)
    }

    /// The choice only authorizes replacing the exact file shown in the comparison.
    @discardableResult
    func keepLocal(_ conflict: NoteConflict, index: Int) -> Bool {
        guard conflicts[index]?.id == conflict.id, saves != nil else { return false }
        syncedTexts[index] = conflict.disk
        conflicts[index] = nil
        scheduleSave(text: slots[index].text, index: index, immediately: true)
        return true
    }

    /// Preserve the rejected draft before letting go of its recovery mirror. A keystroke,
    /// another incoming revision or a folder switch while waiting invalidates the decision.
    @discardableResult
    func keepFile(_ conflict: NoteConflict, index: Int) async -> Bool {
        guard conflicts[index]?.id == conflict.id, let saves else { return false }
        let change = slotChanges[index]
        let local = slots[index].text
        let saved = await withCheckedContinuation { continuation in
            saves.history.archive(local, index: index, includeEmpty: true) { continuation.resume(returning: $0) }
        }
        guard self.saves === saves, conflicts[index]?.id == conflict.id else { return false }
        guard saved else {
            historyFailures.insert(index)
            return false
        }
        historyFailures.remove(index)
        guard slotChanges[index] == change,
              let snapshot = await refreshSnapshot(), conflict.matches(snapshot[index]),
              self.saves === saves, conflicts[index]?.id == conflict.id,
              slotChanges[index] == change else { return false }
        slots[index].text = conflict.disk
        syncedTexts[index] = conflict.disk
        slotChanges[index] += 1
        conflicts[index] = nil
        recovery.discard(index: index)
        historyRevision[index, default: 0] &+= 1
        if let search { updateSearch(search.query) }
        return true
    }

    private func closeFolderOverUnreadableSlots(_ indices: [Int]) {
        contentFolderKey = nil
        suspendFileStore()
        folderUnreadableHandler?(indices)
    }

    /// Attaches a notes folder. A suspended edit can resume automatically only when the file
    /// has not diverged from its last confirmed state.
    ///
    /// Text a dead session left unwritten is surfaced as a recovery offer instead of being applied
    /// or discarded silently.
    func attachFileStore(_ store: NotesFileStore) async {
        let folderKey = store.identity.canonical
        // "Resuming" means the text in the slots was read from, or written to, this very folder, and
        // the folder was only suspended, not detached. Being pointed at it once is not enough: a read
        // that never answered leaves the previous folder's notes in the slots, and treating those as
        // owed to this folder would write them into it. A detach forgets the claim, so the folder's
        // own content wins when it comes back.
        let resuming = contentFolderKey == folderKey && attachedPath == folderKey
        closeSearch()
        if attachedPath != folderKey {
            conflicts = [:]
            historyFailures.removeAll()
            cursors.useFolder(folderKey)
            editorSession = UUID()
            // Even a folder that never answered can own typed text. Clear it before switching
            // mirror scopes. A retry of that same folder keeps its active draft.
            for index in slots.indices { slots[index].text = "" }
            syncedTexts = Array(repeating: "", count: slots.count)
            contentFolderKey = nil
            recovery = recovery.scoped(to: store.identity)
        }
        let token = UUID()
        fileStoreToken = token
        // No folder takes writes until this one has been read: a keystroke made meanwhile lands in
        // the mirror only, and the comparison below decides whether it is owed to the folder. The
        // previous folder's handle goes too, so nothing typed now can reach it.
        saves?.cancelAll()
        saves = nil
        versionSession = nil
        externalChangeMonitor?.stop()
        externalChangeMonitor = nil
        attachedPath = folderKey
        isFolderStalled = false
        offeredFiles = [:]
        var offers: [RecoveryOffer] = []
        recoveryOffers = offers

        let snapshot = await folderSession.read(store, count: slots.count)
        guard fileStoreToken == token else { return }
        if case .superseded = snapshot { return }
        guard case .loaded(let diskTexts) = snapshot else {
            // The folder is not answering. Say so and keep the text we hold instead of starting up
            // as an empty, unreachable note.
            isFolderStalled = true
            suspendFileStore()
            folderStalledHandler?()
            return
        }
        if diskTexts.contains(.folderUnavailable) {
            suspendFileStore()
            fileErrorHandler?()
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
        await folderSession.createMissingFiles(in: store, count: slots.count)
        guard fileStoreToken == token else { return }

        // All suspension points are behind us. Until now typing could only write a mirror.
        // Freeze the files we are about to offer so subsequent edits have their own destination.
        let draftsBySlot = recovery.drafts()
        hasMemoryDrafts = recovery.hasMemoryDrafts
        recovery.beginNewSession()
        enableWrites(to: store)
        contentFolderKey = folderKey
        // What this session last confirmed on disk, per slot, before the loop rewrites it.
        let confirmedTexts = syncedTexts
        let priorConflicts = conflicts
        conflicts = [:]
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
            let owedOnResume = resuming && (localText != confirmedTexts[index] || priorConflicts[index] != nil)
            if resuming, diskText != confirmedTexts[index], !confirmedTexts[index].isEmpty {
                archiveObserved(confirmedTexts[index], index: index)
            }
            if resuming, !owedOnResume, !localText.isEmpty, !diskHasNote, unresolved.isEmpty {
                protectExternalRemoval(index: index, missing: diskText == nil)
                continue
            }
            // A note the user emptied is owed too: requiring text here would bring the old content back.
            if localText != diskText, unresolved.allSatisfy({ $0.text == localText }),
               owedOnResume || (typedBeforeRead && !localText.isEmpty) {
                // Written through the folder's write queue like any other save: a write parked by
                // the provider must not freeze the app, and must not be overtaken by an older one.
                if owedOnResume, priorConflicts[index] != nil || (diskText != nil && diskText != confirmedTexts[index]) {
                    conflicts[index] = NoteConflict(disk: diskText ?? "", missing: diskText == nil)
                } else {
                    syncedTexts[index] = diskText ?? ""
                }
                scheduleSave(text: localText, index: index, immediately: true, replacing: unresolved.map(\.url))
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
        if let search { updateSearch(search.query) }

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
        if let search { updateSearch(search.query) }
        scheduleSave(text: offer.text, index: offer.index, immediately: true, replacing: files)
    }

    /// Drops unwritten text in favour of what the folder holds.
    func declineRecovery(_ offer: RecoveryOffer) {
        guard recoveryOffers.contains(offer), let files = offeredFiles.removeValue(forKey: offer.index) else { return }
        recoveryOffers.removeAll { $0.index == offer.index }
        recovery.discard(files: files)
    }

    /// Stops using the folder after a fatal error, keeping typed text for the next attempt.
    func suspendFileStore() {
        folderSession.invalidate()
        fileStoreToken = UUID()
        saves?.cancelAll()
        saves = nil
        versionSession = nil
        externalChangeMonitor?.stop()
        externalChangeMonitor = nil
    }

    /// Forgets the folder for good: on an explicit folder change the in-memory state is stale.
    func detachFileStore() {
        closeSearch()
        cursors.useFolder(nil)
        editorSession = UUID()
        suspendFileStore()
        conflicts = [:]
        attachedPath = nil
        contentFolderKey = nil
        isFolderStalled = false
        syncedTexts = Array(repeating: "", count: slots.count)
        offeredFiles = [:]
        recoveryOffers = []
    }

    /// Waits for the writes scheduled so far, including a pending debounce. A retry scheduled by a
    /// failure along the way is not waited for.
    func flushPendingSaves() async {
        await saves?.waitForCurrentWrites()
    }

    /// Writes queued text without waiting for the debounce, used when the app is terminating.
    ///
    /// The writes go through the folder's write queue, behind anything already on it, and the wait is
    /// bounded: a folder that does not answer must not keep the app from quitting. Whatever has not
    /// landed by then stays in the mirror, and the next launch offers it back.
    func flushPendingSaveSynchronously(timeout: TimeInterval = 2) {
        saves?.flushBeforeExit(timeout: timeout)
    }

    /// Reads the folder off the main actor: on a synced drive a healthy read of seven files can
    /// still block for hundreds of milliseconds while the provider is catching up.
    func refreshFromDisk() async {
        _ = await refreshSnapshot()
    }

    private func refreshSnapshot() async -> [SlotRead]? {
        guard let fileStore = saves?.store, !isFolderStalled else { return nil }
        let expectedToken = fileStoreToken
        let changesBefore = slotChanges
        let outcome = await folderSession.read(fileStore, count: slots.count)
        guard fileStoreToken == expectedToken else { return nil }
        if case .superseded = outcome { return nil }
        guard case .loaded(let texts) = outcome else {
            isFolderStalled = true
            suspendFileStore()
            folderStalledHandler?()
            return nil
        }
        if texts.contains(.folderUnavailable) {
            suspendFileStore()
            fileErrorHandler?()
            return nil
        }
        let unreadable = texts.indices.filter { texts[$0] == .unreadable }
        guard unreadable.isEmpty else {
            // A note went unreadable under an open folder. The next save to it would replace whatever
            // it now holds, so writing stops before any keystroke can. The text we hold is no longer
            // known to match the folder: on reopening, the folder's content wins and anything still
            // owed is offered back rather than written over it.
            closeFolderOverUnreadableSlots(unreadable)
            return nil
        }
        // A slot that saw a keystroke, or one of our writes landing, while we were reading is behind
        // in this snapshot: applying it would put older text back. The other slots are current, and
        // dropping them too would miss an external edit until the next file event.
        let settled = Set(slots.indices.filter { slotChanges[$0] == changesBefore[$0] })
        applyDiskSnapshot(texts, to: settled)
        return texts
    }

    /// Lands every queued mirror. Called before the synchronous write on termination: that write
    /// can stall forever on an unreachable folder, and the text has to be safe before it does.
    func settleRecoveryForTermination() {
        cursors.persist()
        recovery.settle()
        hasMemoryDrafts = recovery.hasMemoryDrafts
    }

    /// Keep a durable recovery offer as well as a history entry. An external
    /// deletion can be a temporary sync gap, so never recreate the file here.
    private func protectExternalRemoval(index: Int, missing: Bool) {
        conflicts[index] = NoteConflict(disk: "", missing: missing)
        recovery.mirror(text: slots[index].text, index: index)
        slotChanges[index] += 1
    }

    private func applyDiskSnapshot(_ reads: [SlotRead], to indices: Set<Int>) {
        var changed = false
        for index in slots.indices where indices.contains(index) {
            let read = reads[index]
            guard read != .unreadable else { continue }
            let diskText = read.text ?? ""
            if let conflict = conflicts[index] {
                if !conflict.matches(read) {
                    archiveObserved(conflict.disk, index: index)
                    if let text = read.text, text.utf8.elementsEqual(slots[index].text.utf8) {
                        syncedTexts[index] = text
                        conflicts[index] = nil
                        recovery.discard(index: index)
                    } else {
                        conflicts[index] = NoteConflict(disk: diskText, missing: read == .missing)
                    }
                    slotChanges[index] += 1
                }
                continue
            }
            guard saves?.isPending(index) == false else { continue }
            // Our own write coming back through the file monitor.
            if diskText.utf8.elementsEqual(syncedTexts[index].utf8) { continue }
            // Unsaved local typing is authoritative; the disk copy is behind, not ahead.
            if slots[index].text != syncedTexts[index] { continue }
            archiveObserved(syncedTexts[index], index: index)
            if diskText.isEmpty {
                protectExternalRemoval(index: index, missing: read == .missing)
                continue
            }
            syncedTexts[index] = diskText
            slots[index].text = diskText
            changed = true
        }
        if changed, let search { updateSearch(search.query) }
    }
}
