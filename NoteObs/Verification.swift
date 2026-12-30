import AppKit
import Foundation

// The scenarios below are the project's regression suite. They are deliberately kept in the app
// target instead of an XCTest file: a Command Line Tools installation has no XCTest module, so
// `swift test` reports success while running zero tests. `NoteObs --verify` runs them on any
// machine, and Tests/NoteObsTests only forwards into this list for people who do have Xcode.

public struct VerificationFailure: Error, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

public func vexpect(_ condition: @autoclosure() -> Bool, _ message: String) throws {
    if !condition() { throw VerificationFailure(message) }
}

public func vexpectEqual<T: Equatable>(
    _ actual: @autoclosure() throws -> T,
    _ expected: @autoclosure() throws -> T,
    _ message: String
) throws {
    let value = try actual()
    let target = try expected()
    if value != target { throw VerificationFailure("\(message): expected \(target), got \(value)") }
}

public struct VerificationCase: Sendable {
    public let name: String
    public let run: @MainActor () async throws -> Void

    public init(name: String, run: @escaping @MainActor () async throws -> Void) {
        self.name = name
        self.run = run
    }
}

/// A settings store that only lives inside the check, so folder-resolution scenarios leave no files
/// behind in the user's preferences.
final class InMemorySettingsStore: SettingsStore {
    private var values: [String: Any] = [:]

    func object(forKey key: String) -> Any? { values[key] }

    func string(forKey key: String) -> String? { values[key] as? String }

    func data(forKey key: String) -> Data? { values[key] as? Data }

    func set(_ value: Any?, forKey key: String) {
        if let value {
            values[key] = value
        } else {
            values.removeValue(forKey: key)
        }
    }
}

private extension RecoveryStore {
    func contents(ofSlotAt index: Int) -> String? {
        drafts()[index]?.first?.text
    }
}

enum VerificationWorkspace {
    static let folderPrefix = "NoteObsVerify-"

    static func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(folderPrefix)\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func slotURL(_ folder: URL, _ slot: Int) -> URL {
        folder.appendingPathComponent("slot\(slot + 1).md")
    }

    /// Bookmarks hand back `/private/var/...` where the path was stored as `/var/...`, so folder
    /// identity is compared after resolving symlinks.
    static func samePath(_ lhs: String?, _ rhs: String?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        return (lhs as NSString).resolvingSymlinksInPath == (rhs as NSString).resolvingSymlinksInPath
    }

    static func read(_ url: URL) throws -> String {
        try String(contentsOf: url, encoding: .utf8)
    }

    /// Mirrors are written off the main actor so typing never waits on them; the checks wait for
    /// the mirror to appear instead of assuming it already landed.
    static func waitForMirror(_ store: RecoveryStore, index: Int, timeout: TimeInterval = 3) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = store.contents(ofSlotAt: index) { return text }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return nil
    }

    static func waitForMirrorToClear(_ store: RecoveryStore, index: Int, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if store.contents(ofSlotAt: index) == nil { return true }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return false
    }

    /// Makes the folder refuse writes to one slot, the way a busy sync provider does.
    static func blockSlot(_ url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
}

@MainActor
public enum NotesVerificationSuite {
    /// Building the list needs no main-actor state; only the scenario bodies do.
    nonisolated public static var cases: [VerificationCase] {
        [
            VerificationCase(name: "early typing survives an unavailable recovery directory") { try await testFailedMirrorDuringOpen() },
            VerificationCase(name: "a redirected folder link cannot receive queued writes") { try await testRedirectedFolder() },
            VerificationCase(name: "external deletion preserves a recoverable note") { try await testExternalRemoval(missing: true) },
            VerificationCase(name: "external clearing preserves a recoverable note") { try await testExternalRemoval(missing: false) },
            VerificationCase(name: "deletion during a pending edit requires review") { try await testDeletionDuringSave() },
            VerificationCase(name: "a returning file invalidates an old deletion choice") { try await testReturningFile() },
            VerificationCase(name: "accepting deletion keeps a history copy without rewriting the file") { try await testAcceptDeletion() },
            VerificationCase(name: "changes during slot creation reach the editor") { try await testChangeDuringOpen() },
            VerificationCase(name: "superseded writes leave no intermediate versions") { try await testCoalescedQueuedWrites() },
            VerificationCase(name: "list markers, indentation and line endings continue on Return") { try testListContinuation() },
            VerificationCase(name: "empty markers exit while plain text and selections use standard editing") { try testListExitAndPlainText() },
            VerificationCase(name: "save indicators track each retry independently") { try await testSaveStatesBySlot() },
            VerificationCase(name: "ZIP import reads Unicode, compressed notes and both conflict variants") { try await testReadExportedArchive() },
            VerificationCase(name: "ZIP import rejects extra, missing and malformed files") { try await testArchiveMembership() },
            VerificationCase(name: "ZIP import checks CRC and UTF-8 before preview") { try await testArchiveIntegrity() },
            VerificationCase(name: "ZIP import rejects linked notes") { try await testArchiveRejectsLinks() },
            VerificationCase(name: "ZIP import bounds the combined expanded note size") { try await testExpandedArchiveLimit() },
            VerificationCase(name: "ZIP import bounds the input size") { try await testArchiveSizeLimit() },
            VerificationCase(name: "selective restore archives replaced text and permits explicit clearing") { try await testSelectiveRestore() },
            VerificationCase(name: "a stale selection blocks the whole editor update") { try await testStaleRestoreSelection() },
            VerificationCase(name: "an external edit during ZIP restore becomes a conflict") { try await testRestoreExternalChange() },
            VerificationCase(name: "ZIP export freezes pending edits and only includes the seven notes") { try await testExportSnapshot() },
            VerificationCase(name: "ZIP export keeps both sides of an unresolved conflict") { try await testExportConflict() },
            VerificationCase(name: "export protects Markdown files and waits for recovery choices") { try await testExportGuard() },
            VerificationCase(name: "isolated editor preferences survive a restart") { try testEditorPreferences() },
            VerificationCase(name: "typing persists the selected slot") { try await testUpdateTextPersistsSelectedSlot() },
            VerificationCase(name: "sequential updates keep the newest value") { try await testSequentialUpdatesKeepNewestValue() },
            VerificationCase(name: "external edits are picked up from disk") { try await testRefreshFromDiskPicksUpExternalChanges() },
            VerificationCase(name: "a stale disk revision does not clobber newer typing") { try await testStaleDiskRevisionDoesNotClobberNewerLocalTyping() },
            VerificationCase(name: "restore saves the replaced version and tracks outside edits") { try await testVersionRestore() },
            VerificationCase(name: "versions are bounded and isolated by folder and note") { try await testVersionLimitAndScope() },
            VerificationCase(name: "keeping the file preserves the latest draft and other slots") { try await testTakeFileAfterConflict() },
            VerificationCase(name: "both choices revalidate an updated conflict") { try await testConflictChangesDuringReview() },
            VerificationCase(name: "a conflict at exit survives as a recovery offer") { try await testConflictAtExit() },
            VerificationCase(name: "retry rechecks the file before replacing it") { try await testRetryAfterExternalEdit() },
            VerificationCase(name: "resuming offline edits checks the file for conflicts") { try await testConflictOnResume() },
            VerificationCase(name: "queued saves and matching edits do not create false conflicts") { try await testQueuedWriteBaseline() },
            VerificationCase(name: "restoring a version rechecks the file against the last read") { try await testRestoreWithConflict() },
            VerificationCase(name: "a failed local backup stops replacement until retry") { try await testHistoryFailureProtectsNote() },
            VerificationCase(name: "a transient empty read does not wipe a note") { try await testTransientEmptyReadDoesNotWipeLocalNote() },
            VerificationCase(name: "a temporarily missing file does not wipe a note") { try await testTemporarilyMissingFileDoesNotWipeLocalNote() },
            VerificationCase(name: "our own save echo is ignored by the refresh") { try await testOwnSaveEchoIsIgnoredByRefresh() },
            VerificationCase(name: "switching slots writes the pending text immediately") { try await testSwitchingSlotsWritesPendingTextImmediately() },
            VerificationCase(name: "synchronous flush writes before the debounce elapses") { try await testSynchronousFlushWritesPendingTextBeforeDebounceElapses() },
            VerificationCase(name: "a blocked slot file keeps text and writes it on retry") { try await testBlockedSlotFileKeepsTextAndWritesItOnRetry() },
            VerificationCase(name: "a fatal failure keeps text until the same folder returns") { try await testFatalFailureKeepsTextUntilTheSameFolderIsPickedAgain() },
            VerificationCase(name: "an explicit folder change adopts the new folder content") { try await testExplicitFolderChangeAdoptsTheNewFolderContent() },
            VerificationCase(name: "missing slot files are created without touching existing ones") { try await testEnsureSlotFilesCreatesMissingFiles() },
            VerificationCase(name: "a missing slot file reads as absent, not empty") { try await testLoadSnapshotReportsMissingAsNil() },
            VerificationCase(name: "a write failure keeps the folder when the folder is fine") { try await testWriteFailureClassification() },
            VerificationCase(name: "text the folder never took survives a lost process") { try await testUnwrittenTextSurvivesALostProcess() },
            VerificationCase(name: "a confirmed save leaves no recovery offer") { try await testConfirmedSaveLeavesNoRecoveryOffer() },
            VerificationCase(name: "an external edit does not raise a false recovery") { try await testExternalEditDoesNotRaiseAFalseRecovery() },
            VerificationCase(name: "declining a recovery keeps the folder copy") { try await testDecliningRecoveryKeepsTheFolderCopy() },
            VerificationCase(name: "one folder's unwritten text is not offered for another") { try await testRecoveryIsScopedToItsFolder() },
            VerificationCase(name: "a read that outlasts its deadline is abandoned") { try await testAReadThatOutlastsItsDeadlineIsAbandoned() },
            VerificationCase(name: "a long polling interval cannot extend a folder read deadline") { try await testDeadlineBeforeFirstPoll() },
            VerificationCase(name: "typing with no reachable folder still lands in the mirror") { try await testTypingWithoutAReachableFolderStillLandsInTheMirror() },
            VerificationCase(name: "a watch stops even while its folder is still opening") { try await testMonitorStopsWhileASilentFolderIsBeingOpened() },
            VerificationCase(name: "the same folder under two spellings keeps one mirror") { try await testMirrorFollowsTheFolderNotItsSpelling() },
            VerificationCase(name: "a burst of queued drafts preserves the last edit after cleanup") { try await testMirrorBurst() },
            VerificationCase(name: "large Unicode notes only restyle the edited paragraph") { try await testUnicodeStyling() },
            VerificationCase(name: "a slow folder probe cannot win a later selection") { try await testOverlappingOpens() },
            VerificationCase(name: "typing restyles only the line it touched") { try await testStylingRescansOnlyTheTouchedLine() },
            VerificationCase(name: "a replaced document or a new font restyles everything") { try await testStylingFallsBackToAFullPass() },
            VerificationCase(name: "deleting a link removes its styling") { try await testStylingDropsARemovedLink() },
            VerificationCase(name: "splitting a line restyles the half that moved") { try await testSplittingALineRestylesTheStrandedTail() },
            VerificationCase(name: "the stored bookmark decides which folder opens") { try await testFolderResolutionPrefersTheBookmark() },
            VerificationCase(name: "folder access is released with the handle that took it") { try await testFolderAccessIsReleasedWithTheStore() },
            VerificationCase(name: "Unicode search covers all seven slots") { try await testFindUnicodeMatches() },
            VerificationCase(name: "find moves between matches and wraps in both directions") { try await testSearchNavigation() },
            VerificationCase(name: "search sees pending drafts and cancels stale queries") { try await testPendingSearchAndCancellation() },
            VerificationCase(name: "search follows external edits") { try await testSearchRefresh() },
            VerificationCase(name: "individual insertion points survive a restart") { try await testCursorPersistence() },
            VerificationCase(name: "cursor positions are safe across folders and shorter notes") { try await testCursorIsolation() },
            VerificationCase(name: "search shortcuts leave normal editing alone") { try await testSearchKeys() },
            VerificationCase(name: "global quick access has distinct presets and an off switch") { try await testQuickAccessChoices() },
            VerificationCase(name: "the note shortcuts are recognised once") { try await testShortcutKeysMapToSlotMoves() },
            VerificationCase(name: "a legacy bookmark cannot override a newer path") { try await testFolderSelectionMigration() },
            VerificationCase(name: "an older timeout cannot suspend a healthy folder") { try await testOutdatedTimeout() },
            VerificationCase(name: "settings survive a bundle identifier change") { try await testSettingsSurviveABundleIdentifierChange() },
            VerificationCase(name: "unwritten text survives the rename of the recovery directory") { try await testRecoveryDirectoryFollowsTheRename() },
            VerificationCase(name: "an unreadable slot file is reported, never read as an empty note") { try await testUnreadableSlotFileIsNotAnEmptyNote() },
            VerificationCase(name: "an unreadable slot keeps the folder closed and the file intact") { try await testUnreadableSlotIsNeverOverwritten() },
            VerificationCase(name: "a stalled switch to another folder never copies notes into it") { try await testStalledFolderSwitchDoesNotCopyNotesAcross() },
            VerificationCase(name: "retrying an unreadable folder offers typed text instead of overwriting") { try await testRetryAfterUnreadableOffersInsteadOfOverwriting() },
            VerificationCase(name: "a stalled switch after a detach never copies notes into it") { try await testStalledSwitchAfterDetachDoesNotCopyNotesAcross() },
            VerificationCase(name: "a detached folder that returns keeps its own content") { try await testDetachedFolderReturnsWithItsOwnContent() },
            VerificationCase(name: "a note going unreadable under an open folder stops all writes") { try await testNoteGoingUnreadableWhileOpenStopsWrites() },
            VerificationCase(name: "typing in one note never cancels another note's retry") { try await testTypingElsewhereKeepsAnotherSlotsRetry() },
            VerificationCase(name: "a file without read permission survives saves and quit") { try await testDeniedReadBlocksSave() },
            VerificationCase(name: "declining typing during slot creation leaves the original intact") { try await testDeclineDuringSlotCreation() },
            VerificationCase(name: "a draft in a never-loaded folder stays there on switch") { try await testSwitchFromUnloadedFolder() },
            VerificationCase(name: "a previous draft and early typing both survive a restart") { try await testTwoDraftsSurviveRestart() },
            VerificationCase(name: "declining competing drafts leaves other notes and files intact") { try await testDeclineCompetingDrafts() },
            VerificationCase(name: "quitting during slot creation only saves the local draft") { try await testQuitDuringSlotCreation() },
            VerificationCase(name: "a write refuses to replace a note that will not read") { try await testWriteRefusesAnUnreadableSlot() },
            VerificationCase(name: "late refresh does not undo a newer refresh") { try await testOldRefreshCannotUndoNewerRead() },
            VerificationCase(name: "a symbolic link and its target share draft history") { try await testSymlinkDraftScope() },
            VerificationCase(name: "resolved migration conflicts never return") { try await testResolvedMigrationDoesNotRepeat() },
            VerificationCase(name: "a snapshot read before our write landed does not undo it") { try await testSlowSnapshotDoesNotUndoALandedWrite() },
            VerificationCase(name: "quitting never waits on a write the folder does not answer") { try await testQuittingDoesNotWaitOnAStalledWrite() },
            VerificationCase(name: "typing while a folder is being read never overwrites its notes") { try await testTypingDuringTheFirstReadIsNotWritten() },
            VerificationCase(name: "re-picking the folder never pushes a clean note over a newer one") { try await testRepickingTheFolderKeepsNewerDiskContent() },
            VerificationCase(name: "typing in one note does not hide an external edit to another") { try await testRefreshAppliesSettledSlotsWhileTyping() },
            VerificationCase(name: "a checklist toggle keeps indentation and touches only the marker") { try await testChecklistToggleKeepsTheLine() },
            VerificationCase(name: "only the box of a checklist item is a toggle target") { try await testChecklistBoxIsTheOnlyTarget() },
            VerificationCase(name: "a stalled folder that answers late is opened again by itself") { try await testLateAnswerReopensTheFolder() },
            VerificationCase(name: "a write the folder sits on is shown as not saved") { try await testParkedWriteIsShownAsNotSaved() },
            VerificationCase(name: "a note emptied while the folder was away stays empty") { try await testEmptiedNoteIsNotResurrected() }
        ]
    }

    // MARK: - Scenarios

    static func testListContinuation() throws {
        for (line, next) in [
            ("- one", "- "), ("  * два", "  * "), ("\t+ 🐈", "\t+ "),
            ("- [x] done", "- [ ] "), ("  - [X] done", "  - [ ] "),
            ("+ [ ] todo", "+ [ ] "), ("009. item", "010. "), ("\t9) item", "\t10) ")
        ] {
            let at = NSRange(location: line.utf16.count, length: 0)
            try vexpectEqual(MarkdownList.edit(in: line as NSString, selection: at),
                             MarkdownList.Edit(range: at, text: "\n" + next), "continue \(line)")
        }
        let text = "😀\r\n- one\r\n- two" as NSString
        for position in [text.range(of: "\r\n- two").location, text.length] {
            let caret = NSRange(location: position, length: 0)
            try vexpectEqual(MarkdownList.edit(in: text, selection: caret)?.text, "\r\n- ", "preserve CRLF")
        }
    }

    static func testListExitAndPlainText() throws {
        for line in ["- ", "- [ ] ", "- [x]", "*    ", "10. ", "1) "] {
            let text = "😀\n  " + line
            let caret = NSRange(location: text.utf16.count, length: 0)
            let range = NSRange(location: "😀\n  ".utf16.count, length: line.utf16.count)
            try vexpectEqual(MarkdownList.edit(in: text as NSString, selection: caret),
                             MarkdownList.Edit(range: range, text: ""), "remove only the marker")
        }
        for line in ["", "plain", "1.5 kg", "---", "-word", "1234567890. text", "- text\n"] {
            let caret = NSRange(location: line.utf16.count, length: 0)
            try vexpect(MarkdownList.edit(in: line as NSString, selection: caret) == nil, "leave \(line) alone")
        }
        for range in [NSRange(location: 2, length: 0), NSRange(location: 2, length: 4),
                      NSRange(location: NSNotFound, length: 0)] {
            try vexpect(MarkdownList.edit(in: "- item", selection: range) == nil, "preserve standard edit")
        }
    }

    static func testSaveStatesBySlot() async throws {
        try await withVersions { model, store, _, _ in
            try vexpectEqual(model.saveState(for: 0), .saved, "initial status")
            for index in 0...1 {
                try VerificationWorkspace.blockSlot(store.fileURL(for: index))
                model.select(index: index)
                model.updateText("draft \(index)")
                try vexpectEqual(model.saveState(for: index), .pending, "queued")
            }
            await model.flushPendingSaves()
            try vexpectEqual(model.saveState(for: 0), .delayed, "first failure")
            try vexpectEqual(model.saveState(for: 1), .delayed, "second failure")
            try vexpectEqual(model.saveState(for: 2), .saved, "third untouched")
            try FileManager.default.removeItem(at: store.fileURL(for: 0))
            await model.flushPendingSaves()
            try vexpectEqual(model.saveState(for: 0), .saved, "first retry succeeded")
            try vexpectEqual(model.saveState(for: 1), .delayed, "second still blocked")
            model.suspendFileStore()
            try vexpectEqual(model.saveState(for: 1), .offline, "retry paused")
        }
    }

    private static func unpack(_ snapshot: NoteExport, in folder: URL) async throws -> [String: String] {
        let archive = folder.appendingPathComponent("Копия заметок.zip")
        let output = folder.appendingPathComponent("unpacked")
        try await snapshot.write(to: archive)
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        ditto.arguments = ["-x", "-k", archive.path, output.path]
        try ditto.run()
        ditto.waitUntilExit()
        try vexpectEqual(ditto.terminationStatus, 0, "valid ZIP file")
        let urls = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        return try Dictionary(uniqueKeysWithValues: urls.map { ($0.lastPathComponent, try VerificationWorkspace.read($0)) })
    }

    static func testReadExportedArchive() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Мой архив.zip")
        let texts = ["", "строка\r\n", "📍", "four", "", "six", String(repeating: "блок\n", count: 40_000)]
        let conflicts = [1: NoteConflict(disk: ""), 6: NoteConflict(disk: "из папки")]
        try await NoteExport(texts: texts, conflicts: conflicts).write(to: url)
        let archive = try await NoteArchive.read(from: url)
        try vexpectEqual(archive.entries.map(\.text), texts, "preserved slots and UTF-8")
        try vexpectEqual(archive.entries.map(\.id), Array(0..<7), "ordered by slot")
        try vexpectEqual(archive.entries[1].conflict, "", "empty conflict retained")
        try vexpectEqual(archive.entries[6].conflict, "из папки", "file version retained")
        try vexpect(archive.entries[0].conflict == nil, "no invented conflicts")
    }

    private static func expectInvalidArchive(_ url: URL, _ reason: String) async throws {
        do {
            _ = try await NoteArchive.read(from: url)
            throw VerificationFailure("accepted \(reason)")
        } catch NoteArchive.ReadError.invalid {}
    }

    static func testArchiveMembership() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("notes.zip")
        for count in [6, 8] {
            try await NoteExport(texts: Array(repeating: "", count: count), conflicts: [:]).write(to: url)
            try await expectInvalidArchive(url, "archive with \(count) notes")
        }
        try Data("not a ZIP".utf8).write(to: url)
        try await expectInvalidArchive(url, "non-archive")
    }

    /// Build a fixture independently of the exporter, including raw bytes and symbolic links.
    private static func fixture(in root: URL, compressed: Bool = false) throws -> URL {
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.environment = [:]
        zip.currentDirectoryURL = root
        zip.arguments = ["-q", compressed ? "-1" : "-0", "-y", "-X", "fixture.zip"] + (1...7).map { "slot\($0).md" }
        try zip.run()
        zip.waitUntilExit()
        try vexpectEqual(zip.terminationStatus, 0, "test ZIP created")
        return root.appendingPathComponent("fixture.zip")
    }

    static func testArchiveIntegrity() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        store.ensureSlotFiles(count: 7)
        try store.saveSynchronously(text: "original text", index: 0)
        let url = try fixture(in: root)
        var data = try Data(contentsOf: url)
        guard let range = data.range(of: Data("original text".utf8)) else { throw VerificationFailure("missing payload") }
        data[range.lowerBound] = 65
        try data.write(to: url)
        try await expectInvalidArchive(url, "incorrect checksum")
        try FileManager.default.removeItem(at: url)
        try Data([0xff, 0xfe, 0xff]).write(to: store.fileURL(for: 3))
        do {
            _ = try await NoteArchive.read(from: fixture(in: root))
            throw VerificationFailure("invalid UTF-8 accepted")
        } catch NoteArchive.ReadError.unreadableText(let name) {
            try vexpectEqual(name, "slot4.md", "bad note identified")
        }
    }

    static func testArchiveRejectsLinks() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        try FileManager.default.createSymbolicLink(at: store.fileURL(for: 2), withDestinationURL: store.fileURL(for: 0))
        store.ensureSlotFiles(count: 7)
        try await expectInvalidArchive(fixture(in: root), "symbolic link")
    }

    static func testArchiveSizeLimit() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("large.zip")
        try Data().write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.truncate(atOffset: 64 * 1024 * 1024 + 1)
        try file.close()
        do {
            _ = try await NoteArchive.read(from: url)
            throw VerificationFailure("oversize archive accepted")
        } catch NoteArchive.ReadError.tooLarge {}
    }

    static func testExpandedArchiveLimit() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        store.ensureSlotFiles(count: 7)
        // Sparse input keeps this fixture small on disk. Neither file alone reaches the limit.
        for index in 0...1 {
            let file = try FileHandle(forWritingTo: store.fileURL(for: index))
            try file.truncate(atOffset: 33 * 1024 * 1024)
            try file.close()
        }
        let archive = try fixture(in: root, compressed: true)
        let size = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize
        try vexpect((size ?? Int.max) < 1024 * 1024, "compressed fixture is small")
        do {
            _ = try await NoteArchive.read(from: archive)
            throw VerificationFailure("aggregate expansion limit ignored")
        } catch NoteArchive.ReadError.tooLarge {}
    }

    static func testSelectiveRestore() async throws {
        try await withVersions { model, store, recovery, session in
            let original = model.slots[0].text
            try vexpect(!model.restore([:], session: session), "no implicit restore")
            try vexpect(!model.restore([0: .init(original: original, text: original)], session: session), "identical text skipped")
            try vexpect(model.restore([0: .init(original: original, text: ""),
                                       6: .init(original: "", text: "новая 📚")], session: session), "two notes queued")
            await model.flushPendingSaves()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "", "explicit clear")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 6)), "новая 📚", "seventh note restored")
            let history = try await model.versions(index: 0, session: session)
            try vexpectEqual(history.first?.text, original, "previous text in history")
            try vexpect(recovery.drafts().isEmpty, "no drafts after confirmation")
        }
    }

    static func testStaleRestoreSelection() async throws {
        try await withVersions { model, store, _, session in
            let choices: [Int: NotesViewModel.Replacement] = [
                0: .init(original: model.slots[0].text, text: "first"), 1: .init(original: "", text: "second")
            ]
            model.select(index: 1)
            model.updateText("new local edit")
            try vexpect(!model.restore(choices, session: session), "pending edit protected")
            await model.flushPendingSaves()
            try vexpect(!model.restore(choices, session: session), "outdated preview blocked")
            try vexpectEqual(model.slots[0].text, "original 🗒️", "no partial editor replacement")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 1)), "new local edit", "typing survived")
            await model.attachFileStore(store)
            try vexpect(!model.restore([2: .init(original: "", text: "wrong session")], session: session), "stale session blocked")
        }
    }

    static func testRestoreExternalChange() async throws {
        try await withVersions { model, store, recovery, session in
            let original = model.slots[0].text
            try store.saveSynchronously(text: "external change", index: 0)
            try vexpect(model.restore([0: .init(original: original, text: "from ZIP")], session: session), "restore scheduled")
            await model.flushPendingSaves()
            try vexpectEqual(model.conflicts[0]?.disk, "external change", "unexpected change shown")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "external change", "file preserved")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), "from ZIP", "restored draft preserved")
            try vexpect(!model.restore([0: .init(original: "from ZIP", text: "again")], session: session),
                        "existing conflict protected")
        }
    }

    static func testExportSnapshot() async throws {
        try await withVersions { model, store, _, _ in
            let root = store.folderURL.deletingLastPathComponent()
            let unrelated = store.folderURL.appendingPathComponent("private.md")
            try "unrelated".write(to: unrelated, atomically: true, encoding: .utf8)
            model.select(index: 6)
            model.updateText("Ещё не сохранено 👩🏽‍💻\n")
            guard let snapshot = model.exportSnapshot else { throw VerificationFailure("missing export") }
            model.updateText("later edit")
            let other = root.appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            await model.attachFileStore(try NotesFileStore(url: other))
            let files = try await unpack(snapshot, in: root)
            try vexpectEqual(Set(files.keys), Set((1...7).map { "slot\($0).md" }), "only seven notes")
            try vexpectEqual(files["slot1.md"], "original 🗒️", "original folder")
            try vexpectEqual(files["slot2.md"], "", "empty notes included")
            try vexpectEqual(files["slot7.md"], "Ещё не сохранено 👩🏽‍💻\n", "pending text at export time")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 6)), "", "no forced save")
        }
    }

    static func testExportConflict() async throws {
        try await withVersions { model, store, recovery, _ in
            model.updateText("mine")
            try store.saveSynchronously(text: "theirs", index: 0)
            await model.flushPendingSaves()
            try vexpectEqual(model.saveState(for: 0), .conflict, "conflict shown")
            guard let snapshot = model.exportSnapshot, snapshot.hasConflicts else {
                throw VerificationFailure("missing conflicting versions")
            }
            let files = try await unpack(snapshot, in: store.folderURL.deletingLastPathComponent())
            try vexpectEqual(files.count, 8, "one extra file")
            try vexpectEqual(files["slot1.md"], "mine", "editor text")
            try vexpectEqual(files["slot1-conflict.md"], "theirs", "conflict text")
            try vexpectEqual(model.saveState(for: 0), .conflict, "export leaves decision open")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), "mine", "draft still safe")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "theirs", "disk still safe")
        }
    }

    static func testExportGuard() async throws {
        try await withVersions { model, store, recovery, _ in
            guard let snapshot = model.exportSnapshot else { throw VerificationFailure("no snapshot") }
            do {
                try await snapshot.write(to: store.fileURL(for: 0))
                throw VerificationFailure("export overwrote a note")
            } catch CocoaError.fileWriteInvalidFileName {}
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "original 🗒️", "existing note intact")
            model.detachFileStore()
            try vexpect(model.exportSnapshot == nil, "detached contents unavailable")
            recovery.mirror(text: "draft", index: 0)
            await model.attachFileStore(store)
            try vexpectEqual(model.saveState(for: 0), .recovery, "pending recovery shown")
            try vexpect(model.exportSnapshot == nil, "no ambiguous archive before recovery decision")
        }
    }

    static func testEditorPreferences() throws {
        let preferences = InMemorySettingsStore()
        let settings = AppSettings(preferences: preferences)
        try vexpect(!settings.hasFolderSelection, "test settings start empty")
        settings.notesFolderPath = "/test/folder"
        settings.fontSize = 17
        settings.fontFamily = .serif
        settings.themeColor = NSColor.red
        settings.backgroundOpacity = 0
        settings.windowWidth = 900
        settings.windowHeight = 560
        settings.quickAccessKey = .disabled
        let restored = AppSettings(preferences: preferences)
        try vexpectEqual(restored.notesFolderPath, "/test/folder", "folder selection restored")
        try vexpectEqual(restored.fontSize, 17, "font size restored")
        try vexpectEqual(restored.fontFamily, .serif, "font restored")
        try vexpectEqual(restored.backgroundOpacity, 0, "transparent is distinct from missing")
        try vexpectEqual(restored.windowWidth, 900, "width restored")
        try vexpectEqual(restored.windowHeight, 560, "height restored")
        try vexpectEqual(restored.quickAccessKey, .disabled, "shortcut restored")
        try vexpect(restored.themeColor.redComponent > 0.9, "theme restored")
        let independent = AppSettings(preferences: InMemorySettingsStore())
        try vexpect(!independent.hasFolderSelection, "preferences are scoped to one store")
    }

    static func testUpdateTextPersistsSelectedSlot() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.select(index: 2)
        viewModel.updateText("latest")
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 2)), "latest", "slot3.md")
    }

    static func testSequentialUpdatesKeepNewestValue() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("first")
        viewModel.updateText("second")
        viewModel.updateText("third")
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)), "third", "slot1.md")
    }

    static func testRefreshFromDiskPicksUpExternalChanges() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("initial")
        await viewModel.flushPendingSaves()

        try "external".write(to: VerificationWorkspace.slotURL(folder, 0), atomically: true, encoding: .utf8)
        await viewModel.refreshFromDisk()
        try vexpectEqual(viewModel.slots[0].text, "external", "external edit adopted")
    }

    static func testStaleDiskRevisionDoesNotClobberNewerLocalTyping() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("hello")
        await viewModel.flushPendingSaves()

        // Typing continues while the synced folder hands back an older revision of the file.
        viewModel.updateText("hello world")
        try "hell".write(to: slot, atomically: true, encoding: .utf8)

        await viewModel.refreshFromDisk()
        try vexpectEqual(viewModel.slots[0].text, "hello world", "newer local typing kept")
        await viewModel.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(slot), "hell", "external version left for review")
        guard let conflict = viewModel.conflicts[0] else { throw VerificationFailure("expected conflict") }
        try vexpectEqual(conflict.disk, "hell", "review shows the file")
        viewModel.keepLocal(conflict, index: 0)
        await viewModel.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(slot), "hello world", "newer typing written back after review")
    }

    // Each scenario gets independent note and application-support trees.
    private static func withVersions(
        _ run: (NotesViewModel, NotesFileStore, RecoveryStore, UUID) async throws -> Void
    ) async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let store = try NotesFileStore(url: folder)
        let recovery = RecoveryStore(baseDirectory: root.appendingPathComponent("local"), identity: store.identity)
        let model = NotesViewModel(recoveryBase: recovery.baseDirectory)
        defer { model.detachFileStore(); recovery.settle() }
        try store.saveSynchronously(text: "original 🗒️", index: 0)
        await model.attachFileStore(store)
        guard let session = model.versionSession else { throw VerificationFailure("missing session") }
        try await run(model, store, recovery, session)
    }

    static func testFailedMirrorDuringOpen() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("unavailable")
        try Data([0]).write(to: base)
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "original", index: 0)
        let model = NotesViewModel(recoveryBase: base)
        defer { model.detachFileStore(); model.settleRecoveryForTermination() }
        let gate = OpeningGate()
        model.folderSession.snapshotReader = { store, count in
            gate.pause()
            return store.loadSnapshot(count: count)
        }
        let opening = Task { await model.attachFileStore(store) }
        try await gate.waitUntilPaused()
        model.updateText("early")
        model.updateText("latest")
        gate.resume()
        await opening.value
        try vexpectEqual(model.recoveryOffers, [RecoveryOffer(index: 0, text: "latest")], "lost in-memory draft")
        try vexpect(model.hasMemoryDrafts, "the only copy is in memory")
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "original", "original protected")
        model.folderSession.snapshotReader = { $0.loadSnapshot(count: $1) }
        await model.attachFileStore(store)
        guard let offer = model.recoveryOffers.first else { throw VerificationFailure("missing draft on retry") }
        try FileManager.default.removeItem(at: base)
        model.acceptRecovery(offer)
        await model.flushPendingSaves()
        model.settleRecoveryForTermination()
        try vexpect(!model.hasMemoryDrafts, "confirmed write cleared warning")
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "latest", "accepted draft saved")
    }

    static func testRedirectedFolder() async throws {
        let root = try VerificationWorkspace.makeFolder()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: root) }
        let a = root.appendingPathComponent("a")
        let b = root.appendingPathComponent("b")
        let link = root.appendingPathComponent("alias")
        for url in [a, b] { try fm.createDirectory(at: url, withIntermediateDirectories: false) }
        try fm.createSymbolicLink(at: link, withDestinationURL: a)
        let store = try NotesFileStore(url: link)
        let base = root.appendingPathComponent("recovery")
        let model = NotesViewModel(recoveryBase: base)
        defer { model.detachFileStore() }
        await model.attachFileStore(store)
        model.updateText("private to A")
        try fm.removeItem(at: link)
        try fm.createSymbolicLink(at: link, withDestinationURL: b)
        model.flushPendingSaveSynchronously()
        model.settleRecoveryForTermination()
        try vexpect(model.saveState(for: 0) != .saved, "redirected write was not confirmed")
        store.ensureSlotFiles(count: 7)
        try vexpectEqual(try fm.contentsOfDirectory(atPath: b.path), [], "redirected folder must stay untouched")
        let recovery = RecoveryStore(baseDirectory: base, scopingTo: a.path)
        try vexpectEqual(recovery.contents(ofSlotAt: 0), "private to A", "failed flush retains A's draft")
        try vexpectEqual(store.loadSnapshot(count: 1), [.folderUnavailable], "stale handle cannot read B")
        do {
            try await store.save(text: "also A", index: 1)
            throw VerificationFailure("stale handle accepted a write")
        } catch NotesFileStoreError.folderMissing {}
    }

    static func testExternalRemoval(missing: Bool) async throws {
        try await withVersions { model, store, recovery, session in
            let url = store.fileURL(for: 0)
            let original = model.slots[0].text
            if missing { try FileManager.default.removeItem(at: url) }
            else { try store.saveSynchronously(text: "", index: 0) }
            await model.refreshFromDisk()
            try vexpectEqual(model.saveState(for: 0), .conflict, "external loss must not look saved")
            try vexpectEqual(model.slots[0].text, original, "editor kept last text")
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.first?.text, original, "previous file archived")
            model.settleRecoveryForTermination()
            model.detachFileStore()
            let next = NotesViewModel(recoveryBase: recovery.baseDirectory)
            defer { next.detachFileStore() }
            await next.attachFileStore(store)
            guard let offer = next.recoveryOffers.first else { throw VerificationFailure("lost after restart") }
            try vexpectEqual(offer.text, original, "original offered on restart")
            next.acceptRecovery(offer)
            await next.flushPendingSaves()
            try vexpectEqual(try VerificationWorkspace.read(url), original, "restored original")
        }
    }

    static func testChangeDuringOpen() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "first", index: 0)
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("local"))
        defer { model.detachFileStore() }
        model.folderSession.slotFileCreator = { store, count in
            store.ensureSlotFiles(count: count)
            try? store.saveSynchronously(text: "external", index: 0)
        }
        await model.attachFileStore(store)
        let deadline = ContinuousClock.now + .seconds(3)
        while model.slots[0].text != "external" && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        try vexpectEqual(model.slots[0].text, "external", "the watch must reconcile without another file event")
    }

    static func testDeletionDuringSave() async throws {
        try await withVersions { model, store, recovery, _ in
            let url = store.fileURL(for: 0)
            model.updateText("pending draft")
            try FileManager.default.removeItem(at: url)
            await model.flushPendingSaves()
            try vexpect(model.conflicts[0]?.missing == true, "deletion detected on write")
            try vexpect(!FileManager.default.fileExists(atPath: url.path), "no silent resurrection")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), "pending draft", "draft still safe")
        }
    }

    static func testReturningFile() async throws {
        try await withVersions { model, store, recovery, _ in
            let original = model.slots[0].text
            try FileManager.default.removeItem(at: store.fileURL(for: 0))
            await model.refreshFromDisk()
            guard let removal = model.conflicts[0] else { throw VerificationFailure("missing deletion choice") }
            try store.saveSynchronously(text: original, index: 0)
            let accepted = await model.keepFile(removal, index: 0)
            try vexpect(!accepted && model.conflicts.isEmpty, "expired deletion rejected, identical content reconciled")
            try vexpectEqual(model.slots[0].text, original, "returned note preserved")
            try vexpect(recovery.drafts().isEmpty, "no obsolete recovery prompt")
        }
    }

    static func testAcceptDeletion() async throws {
        try await withVersions { model, store, recovery, session in
            let url = store.fileURL(for: 0)
            let original = model.slots[0].text
            try FileManager.default.removeItem(at: url)
            await model.refreshFromDisk()
            guard let removal = model.conflicts[0] else { throw VerificationFailure("missing deletion choice") }
            let accepted = await model.keepFile(removal, index: 0)
            try vexpect(accepted && model.slots[0].text.isEmpty, "deletion accepted")
            try vexpect(!FileManager.default.fileExists(atPath: url.path), "no file created by the choice")
            try vexpect(recovery.drafts().isEmpty, "resolved draft retired")
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.first?.text, original, "deletion reversible")
        }
    }

    static func testCoalescedQueuedWrites() async throws {
        try await withVersions { model, store, _, session in
            let queue = FileWriteQueue.shared(for: store.folderURL)
            let gate = OpeningGate()
            let blocker = Task { try await queue.perform { gate.pause() } }
            try await gate.waitUntilPaused()
            for n in 1...8 {
                model.updateText("revision \(n)")
                model.select(index: 1)
                model.select(index: 0)
                await Task.yield()
            }
            gate.resume()
            try await blocker.value
            await model.flushPendingSaves()
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.map(\.text), ["original 🗒️"], "only the original was replaced")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "revision 8", "last edit survives")
        }
    }

    static func testVersionRestore() async throws {
        try await withVersions { model, store, recovery, session in
            model.updateText("second")
            model.flushPendingSaveSynchronously()
            try store.saveSynchronously(text: "third", index: 0)
            await model.refreshFromDisk()
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.map(\.text), ["second", "original 🗒️"], "exit and external snapshots")
            guard let original = items.last else { throw VerificationFailure("no original") }
            try vexpect(model.restore(original, index: 0, session: session), "restored")
            try vexpect(!model.restore(original, index: 0, session: session), "pending edit protected")
            await model.flushPendingSaves()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), original.text, "restore landed")
            let persisted = try await NoteHistory(recovery: recovery).versions(index: 0)
            try vexpectEqual(persisted.first?.text, "third", "restore can be reversed")
            try vexpectEqual(try FileManager.default.contentsOfDirectory(atPath: store.folderURL.path).count, 7,
                             "only notes belong in the shared folder")
            try vexpect(recovery.drafts().isEmpty, "versions are not recovery offers")
        }
    }

    static func testVersionLimitAndScope() async throws {
        try await withVersions { model, store, recovery, session in
            let history = NoteHistory(recovery: recovery)
            for i in 0...NoteHistory.limit { try history.archiveBeforeWrite("version \(i)", index: 0) }
            try history.archiveBeforeWrite("version \(NoteHistory.limit)", index: 0)
            let items = try await history.versions(index: 0)
            try vexpectEqual(items.count, NoteHistory.limit, "bounded history")
            try vexpectEqual(items.last?.text, "version 1", "only oldest expired")
            let otherSlot = try await history.versions(index: 1)
            try vexpect(otherSlot.isEmpty, "slot isolation")
            let other = store.folderURL.deletingLastPathComponent().appendingPathComponent("other")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            await model.attachFileStore(try NotesFileStore(url: other))
            guard let next = model.versionSession, let item = items.first else { throw VerificationFailure("missing item") }
            let otherFolder = try await model.versions(index: 0, session: next)
            try vexpect(otherFolder.isEmpty, "folder isolation")
            try vexpect(!model.restore(item, index: 0, session: session), "expired comparison ignored")
        }
    }

    static func testTakeFileAfterConflict() async throws {
        try await withVersions { model, store, recovery, session in
            model.updateText("local")
            try store.saveSynchronously(text: "remote", index: 0)
            model.select(index: 1)
            await model.flushPendingSaves()
            guard let conflict = model.conflicts[0] else { throw VerificationFailure("no conflict on switch") }
            model.updateText("other slot")
            model.select(index: 0)
            model.updateText("latest local")
            await model.flushPendingSaves()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "remote", "autosave paused")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 1)), "other slot", "other slot saved")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), "latest local", "mirror kept up")
            let accepted = await model.keepFile(conflict, index: 0)
            try vexpect(accepted && model.conflicts.isEmpty, "file accepted")
            try vexpectEqual(model.slots[0].text, "remote", "editor updated")
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.first?.text, "latest local", "discarded local version preserved")
            try vexpect(recovery.drafts().isEmpty, "decision cleared mirror")
        }
    }

    static func testConflictChangesDuringReview() async throws {
        try await withVersions { model, store, _, session in
            model.updateText("mine")
            try store.saveSynchronously(text: "theirs", index: 0)
            await model.flushPendingSaves()
            guard let first = model.conflicts[0] else { throw VerificationFailure("no conflict") }
            try store.saveSynchronously(text: "newer", index: 0)
            let stale = await model.keepFile(first, index: 0)
            try vexpect(!stale && !model.keepLocal(first, index: 0), "expired choices rejected")
            guard let second = model.conflicts[0] else { throw VerificationFailure("lost conflict") }
            try vexpectEqual(second.disk, "newer", "updated comparison")
            model.keepLocal(second, index: 0)
            try store.saveSynchronously(text: "newest", index: 0)
            await model.flushPendingSaves()
            guard let third = model.conflicts[0] else { throw VerificationFailure("unchecked overwrite") }
            try vexpectEqual(third.disk, "newest", "save revalidated the chosen version")
            model.keepLocal(third, index: 0)
            await model.flushPendingSaves()
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.first?.text, "newest", "file archived before replacement")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "mine", "local choice saved")
        }
    }

    static func testConflictAtExit() async throws {
        try await withVersions { model, store, recovery, _ in
            model.updateText("pending")
            try store.saveSynchronously(text: "changed", index: 0)
            model.settleRecoveryForTermination()
            model.flushPendingSaveSynchronously()
            model.detachFileStore()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "changed", "exit respects file")
            let next = NotesViewModel(recoveryBase: recovery.baseDirectory)
            await next.attachFileStore(store)
            try vexpectEqual(next.recoveryOffers.first?.text, "pending", "unconfirmed text offered at launch")
            try vexpectEqual(next.slots[0].text, "changed", "external edit intact")
        }
    }

    static func testRetryAfterExternalEdit() async throws {
        try await withVersions { model, store, _, _ in
            let url = store.fileURL(for: 0)
            try VerificationWorkspace.blockSlot(url)
            model.updateText("queued")
            await model.flushPendingSaves()
            try vexpect(model.isSaveFailing, "transient failure")
            try FileManager.default.removeItem(at: url)
            try store.saveSynchronously(text: "replacement", index: 0)
            await model.flushPendingSaves()
            try vexpectEqual(model.conflicts[0]?.disk, "replacement", "retry stopped on conflict")
            try vexpect(!model.isSaveFailing, "no retry while awaiting review")
        }
    }

    static func testConflictOnResume() async throws {
        try await withVersions { model, store, _, _ in
            model.suspendFileStore()
            model.updateText("offline")
            try store.saveSynchronously(text: "online", index: 0)
            await model.attachFileStore(store)
            await model.flushPendingSaves()
            try vexpectEqual(model.slots[0].text, "offline", "local edit kept")
            try vexpectEqual(model.conflicts[0]?.disk, "online", "remote edit offered")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "online", "resume guarded")
        }
    }

    static func testQueuedWriteBaseline() async throws {
        try await withVersions { model, store, _, session in
            let queue = FileWriteQueue.shared(for: store.folderURL)
            let gate = OpeningGate()
            Task { try await queue.perform { gate.pause() } }
            try await gate.waitUntilPaused()
            model.updateText("first")
            model.select(index: 1)
            await Task.yield()
            model.select(index: 0)
            model.updateText("second")
            gate.resume()
            model.flushPendingSaveSynchronously()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "second", "own queued save recognized")
            let items = try await model.versions(index: 0, session: session)
            try vexpectEqual(items.last?.text, "original 🗒️", "original retained")
            model.updateText("identical")
            try store.saveSynchronously(text: "identical", index: 0)
            await model.flushPendingSaves()
            try vexpect(model.conflicts.isEmpty, "matching concurrent edits are harmless")
        }
    }

    static func testRestoreWithConflict() async throws {
        try await withVersions { model, store, recovery, session in
            model.updateText("second")
            model.flushPendingSaveSynchronously()
            let items = try await model.versions(index: 0, session: session)
            guard let first = items.first else { throw VerificationFailure("missing revision") }
            try store.saveSynchronously(text: "", index: 0)
            try vexpect(model.restore(first, index: 0, session: session), "restoring in the editor")
            await model.flushPendingSaves()
            try vexpectEqual(model.conflicts[0]?.disk, "", "empty external file is a real conflict")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "", "file untouched")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), first.text, "restore mirrored")
            let history = try await model.versions(index: 0, session: session)
            try vexpectEqual(history.first?.text, "second", "previous text still available")
        }
    }

    static func testHistoryFailureProtectsNote() async throws {
        try await withVersions { model, store, recovery, _ in
            let obstruction = recovery.directoryURL.appendingPathComponent("history")
            try "occupied".write(to: obstruction, atomically: true, encoding: .utf8)
            model.updateText("new")
            await model.flushPendingSaves()
            try vexpect(model.isSaveFailing && model.historyFailures.contains(0), "backup failure reported")
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "original 🗒️", "note protected")
            try vexpectEqual(recovery.contents(ofSlotAt: 0), "new", "pending change safe")
            try FileManager.default.removeItem(at: obstruction)
            await model.flushPendingSaves()
            try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "new", "retry saved change")
            try vexpect(model.historyFailures.isEmpty, "successful retry cleared warning")
        }
    }

    static func testTransientEmptyReadDoesNotWipeLocalNote() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("important note")
        await viewModel.flushPendingSaves()

        try "".write(to: slot, atomically: true, encoding: .utf8)
        await viewModel.refreshFromDisk()
        try vexpectEqual(viewModel.slots[0].text, "important note", "note survived the empty read")
    }

    static func testTemporarilyMissingFileDoesNotWipeLocalNote() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("important note")
        await viewModel.flushPendingSaves()

        try FileManager.default.removeItem(at: VerificationWorkspace.slotURL(folder, 0))
        await viewModel.refreshFromDisk()
        try vexpectEqual(viewModel.slots[0].text, "important note", "note survived the missing file")
    }

    static func testOwnSaveEchoIsIgnoredByRefresh() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("typed locally")
        await viewModel.flushPendingSaves()

        await viewModel.refreshFromDisk()
        try vexpectEqual(viewModel.slots[0].text, "typed locally", "own echo left the buffer alone")
    }

    static func testSwitchingSlotsWritesPendingTextImmediately() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("first slot")
        viewModel.select(index: 3)
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)), "first slot", "outgoing slot flushed")
        try vexpectEqual(viewModel.selectedIndex, 3, "selection moved")
    }

    static func testSynchronousFlushWritesPendingTextBeforeDebounceElapses() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("synced")
        await viewModel.flushPendingSaves()

        viewModel.updateText("synced and then some")
        viewModel.flushPendingSaveSynchronously()

        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)), "synced and then some", "terminating flush")
    }

    static func testBlockedSlotFileKeepsTextAndWritesItOnRetry() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        // Something else owns the slot name right now: a directory the atomic write cannot replace.
        try FileManager.default.removeItem(at: slot)
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)

        viewModel.updateText("keep me")
        await viewModel.flushPendingSaves()

        try vexpect(viewModel.isSaveFailing, "the failing save is surfaced")
        try vexpectEqual(viewModel.slots[0].text, "keep me", "text kept in memory")
        try vexpect(FileManager.default.fileExists(atPath: slot.path), "the blocking entry was left alone")

        try FileManager.default.removeItem(at: slot)
        await viewModel.flushPendingSaves()

        try vexpect(!viewModel.isSaveFailing, "retry reported success")
        try vexpectEqual(try VerificationWorkspace.read(slot), "keep me", "retry wrote the text")
    }

    static func testFatalFailureKeepsTextUntilTheSameFolderIsPickedAgain() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: recoveryBase) }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        var reportedFatal = false
        viewModel.fileErrorHandler = { reportedFatal = true }

        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("synced before the drive vanished")
        await viewModel.flushPendingSaves()

        try FileManager.default.removeItem(at: folder)
        viewModel.updateText("synced before the drive vanished plus more")
        await viewModel.flushPendingSaves()

        try vexpect(reportedFatal, "the fatal error was reported")
        try vexpectEqual(viewModel.slots[0].text, "synced before the drive vanished plus more", "text kept after the folder vanished")

        // What the app does on a fatal error: keep the text, drop the folder handle.
        viewModel.suspendFileStore()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)),
            "synced before the drive vanished plus more",
            "text written once the folder returned"
        )
        try? FileManager.default.removeItem(at: folder)
    }

    static func testExplicitFolderChangeAdoptsTheNewFolderContent() async throws {
        let oldFolder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: oldFolder) }
        let newFolder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: newFolder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: oldFolder.path))
        viewModel.updateText("typed in the old folder")
        await viewModel.flushPendingSaves()

        try "from the new folder".write(to: VerificationWorkspace.slotURL(newFolder, 0), atomically: true, encoding: .utf8)

        viewModel.detachFileStore()
        await viewModel.attachFileStore(try NotesFileStore(path: newFolder.path))

        try vexpectEqual(viewModel.slots[0].text, "from the new folder", "new folder adopted")
        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(oldFolder, 0)), "typed in the old folder", "old folder untouched")
    }

    static func testEnsureSlotFilesCreatesMissingFiles() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = try NotesFileStore(path: folder.path)
        try "keep".write(to: VerificationWorkspace.slotURL(folder, 1), atomically: true, encoding: .utf8)

        store.ensureSlotFiles(count: 3)

        let snapshot = store.loadSnapshot(count: 3)
        try vexpectEqual(snapshot.count, 3, "snapshot covers every slot")
        try vexpectEqual(snapshot[1], .text("keep"), "existing file untouched")
        try vexpectEqual(snapshot[0], .text(""), "missing file created empty")
        try vexpectEqual(snapshot[2], .text(""), "missing file created empty")
    }

    static func testLoadSnapshotReportsMissingAsNil() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        let store = try NotesFileStore(path: folder.path)
        try vexpectEqual(store.loadSnapshot(count: 2), [.missing, .missing], "absent slots read as missing")
        try vexpect(
            !FileManager.default.fileExists(atPath: VerificationWorkspace.slotURL(folder, 0).path),
            "reading created nothing"
        )
    }

    static func testWriteFailureClassification() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let slot = VerificationWorkspace.slotURL(folder, 0)

        let store = try NotesFileStore(path: folder.path)
        // The folder is healthy but the slot name is taken: transient, the caller should retry.
        try FileManager.default.createDirectory(at: slot, withIntermediateDirectories: true)
        do {
            try await store.save(text: "x", index: 0)
            throw VerificationFailure("blocked write should have failed")
        } catch let error as NotesFileStoreError {
            try vexpectEqual(error, .writeFailed, "blocked slot is a transient failure")
            try vexpect(!error.isFatal, "transient failure keeps the folder attached")
        }
        try FileManager.default.removeItem(at: slot)

        // A folder that is really gone must not be treated as a transient hiccup.
        try FileManager.default.removeItem(at: folder)
        do {
            try store.saveSynchronously(text: "x", index: 0)
            throw VerificationFailure("write into a missing folder should have failed")
        } catch let error as NotesFileStoreError {
            try vexpectEqual(error, .folderMissing, "missing folder is fatal")
            try vexpect(error.isFatal, "fatal failure is reported as such")
        }
    }

    // MARK: - Recovery from a session that died with a write owed

    static func testUnwrittenTextSurvivesALostProcess() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)

        // One view model, one typing session, and the folder stops accepting writes mid-save.
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        try VerificationWorkspace.blockSlot(VerificationWorkspace.slotURL(folder, 0))
        viewModel.updateText("typed while the folder was busy")
        await viewModel.flushPendingSaves()

        try vexpectEqual(
            VerificationWorkspace.waitForMirror(mirrors, index: 0),
            "typed while the folder was busy",
            "the text was mirrored outside the folder"
        )
        viewModel.suspendFileStore()  // stand in for the process going away

        // A fresh session opens the same folder: the mirror is offered, not silently applied.
        let relaunched = NotesViewModel(recoveryBase: recoveryBase)
        await relaunched.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpectEqual(relaunched.recoveryOffers.count, 1, "one recovery offer")
        try vexpectEqual(relaunched.recoveryOffers.first?.text, "typed while the folder was busy", "the offer carries the text")
        try vexpectEqual(relaunched.slots[0].text, "", "the note still shows the folder until the user chooses")

        try FileManager.default.removeItem(at: VerificationWorkspace.slotURL(folder, 0))
        guard let offer = relaunched.recoveryOffers.first else { throw VerificationFailure("offer disappeared") }
        relaunched.acceptRecovery(offer)
        await relaunched.flushPendingSaves()

        try vexpectEqual(relaunched.slots[0].text, "typed while the folder was busy", "accepted text reaches the note")
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)),
            "typed while the folder was busy",
            "accepted text reaches the folder"
        )
        try vexpect(
            VerificationWorkspace.waitForMirrorToClear(mirrors, index: 0),
            "the mirror is cleared once the folder has the text"
        )
        try vexpect(relaunched.recoveryOffers.isEmpty, "the offer list drains after accepting")
    }

    static func testConfirmedSaveLeavesNoRecoveryOffer() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("written and confirmed")
        await viewModel.flushPendingSaves()

        try vexpect(
            VerificationWorkspace.waitForMirrorToClear(mirrors, index: 0),
            "a confirmed save clears its mirror"
        )

        let relaunched = NotesViewModel(recoveryBase: recoveryBase)
        await relaunched.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpect(relaunched.recoveryOffers.isEmpty, "nothing to recover after a clean save")
        try vexpectEqual(relaunched.slots[0].text, "written and confirmed", "the note came from the folder")
    }

    static func testExternalEditDoesNotRaiseAFalseRecovery() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("saved here first")
        await viewModel.flushPendingSaves()

        // The note is edited elsewhere (another app, or another Mac through the cloud) and we relaunch.
        try "edited outside the app".write(
            to: VerificationWorkspace.slotURL(folder, 0),
            atomically: true,
            encoding: .utf8
        )

        let relaunched = NotesViewModel(recoveryBase: recoveryBase)
        await relaunched.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpect(relaunched.recoveryOffers.isEmpty, "an external edit is not a lost write")
        try vexpectEqual(relaunched.slots[0].text, "edited outside the app", "the folder copy is adopted")
    }

    static func testDecliningRecoveryKeepsTheFolderCopy() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        try VerificationWorkspace.blockSlot(slot)
        viewModel.updateText("draft that never landed")
        await viewModel.flushPendingSaves()
        try vexpect(VerificationWorkspace.waitForMirror(mirrors, index: 0) != nil, "draft mirrored")
        viewModel.suspendFileStore()

        // Meanwhile the folder gets its own revision of the note from elsewhere.
        try FileManager.default.removeItem(at: slot)
        try "folder version".write(to: slot, atomically: true, encoding: .utf8)

        let relaunched = NotesViewModel(recoveryBase: recoveryBase)
        await relaunched.attachFileStore(try NotesFileStore(path: folder.path))
        guard let offer = relaunched.recoveryOffers.first else { throw VerificationFailure("no offer to decline") }
        relaunched.declineRecovery(offer)

        try vexpect(
            VerificationWorkspace.waitForMirrorToClear(mirrors, index: 0),
            "declining drops the mirror"
        )
        try vexpectEqual(try VerificationWorkspace.read(slot), "folder version", "the folder copy was left alone")
        try vexpectEqual(relaunched.recoveryOffers.count, 0, "the offer is gone")
    }

    static func testRecoveryIsScopedToItsFolder() async throws {
        let owedFolder = try VerificationWorkspace.makeFolder()
        let otherFolder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: owedFolder)
            try? FileManager.default.removeItem(at: otherFolder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: owedFolder.path))
        try VerificationWorkspace.blockSlot(VerificationWorkspace.slotURL(owedFolder, 0))
        viewModel.updateText("owed to the first folder")
        await viewModel.flushPendingSaves()
        viewModel.suspendFileStore()

        // Opening a different folder must not surface another folder's unwritten text.
        let other = NotesViewModel(recoveryBase: recoveryBase)
        await other.attachFileStore(try NotesFileStore(path: otherFolder.path))
        try vexpect(other.recoveryOffers.isEmpty, "no offers from an unrelated folder")
        try vexpectEqual(other.slots[0].text, "", "the new folder starts empty")
    }

    static func testDeadlineBeforeFirstPoll() async throws {
        let late = ReadResult<Bool>()
        let answer = await FolderSession.readWithinDeadline(
            deadlineNanoseconds: 40_000_000,
            pollingIntervalNanoseconds: 1_000_000_000,
            onLateAnswer: { late.set(true) }
        ) {
            Thread.sleep(forTimeInterval: 0.12)
            return "late"
        }
        try vexpect(answer == nil, "a late answer must not become the folder snapshot")
        let limit = ContinuousClock.now + .seconds(3)
        while late.value == nil && ContinuousClock.now < limit {
            try await Task.sleep(for: .milliseconds(20))
        }
        try vexpect(late.value == true, "the late answer still signals that the folder is accessible")
    }

    /// A folder macOS is still asking about answers nothing at all: the read sits in the kernel for
    /// the life of the process. This is the waiting rule the app uses on such a folder — it gives up
    /// on the read, keeps working, and never picks the abandoned answer back up.
    static func testAReadThatOutlastsItsDeadlineIsAbandoned() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "on the folder".write(to: VerificationWorkspace.slotURL(folder, 0), atomically: true, encoding: .utf8)
        let store = try NotesFileStore(path: folder.path)

        let finished = ReadResult<Bool>()
        let began = Date()
        let outcome: [SlotRead]? = await FolderSession.readWithinDeadline(deadlineNanoseconds: 150_000_000) {
            Thread.sleep(forTimeInterval: 0.6)
            let texts = store.loadSnapshot(count: 1)
            finished.set(true)
            return texts
        }
        let elapsed = Date().timeIntervalSince(began)
        try vexpect(outcome == nil, "a read that outlasts its deadline brings nothing to the app")
        try vexpect(elapsed < 0.5, "the wait gave up at its deadline, not after \(elapsed)s")

        let deadline = Date().addingTimeInterval(3)
        while finished.value != true, Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        try vexpectEqual(finished.value, true, "the abandoned read did finish, out of the app's way")

        // A lost read must not take the folder with it: reads run beside each other, not behind.
        let next = await FolderSession.readWithinDeadline(deadlineNanoseconds: 200_000_000) {
            store.loadSnapshot(count: 1)
        }
        try vexpectEqual(next?.first, .text("on the folder"), "the next read of the same folder is not held up")
    }

    static func testTypingWithoutAReachableFolderStillLandsInTheMirror() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        // What a stall or a fatal folder error leaves behind: no store, but the folder remembered.
        viewModel.suspendFileStore()

        let typed = "typed while the folder was out of reach"
        viewModel.select(index: 1)
        viewModel.updateText(typed)
        try await Task.sleep(nanoseconds: 1_000_000_000)   // outlast the debounce: nothing may be saved

        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)
        try vexpectEqual(mirrors.contents(ofSlotAt: 1), typed, "the note is held outside the folder")
        try vexpectEqual(
            VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 1)),
            "",
            "but the note did not reach the folder that cannot be written"
        )

        // Text the folder never took is offered back to the session that opens it next.
        mirrors.mirror(text: "left over from the lost session", index: 2)
        mirrors.settle()

        let relaunched = NotesViewModel(recoveryBase: recoveryBase)
        await relaunched.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpectEqual(relaunched.recoveryOffers.count, 2, "both unwritten notes come back as offers")
        try vexpectEqual(relaunched.recoveryOffers.last?.text, "left over from the lost session", "the offer holds the note")
    }

    /// Watching a folder means opening it, and an open() on a folder the system is still thinking
    /// about never comes back. Stopping the watch is what the app does next — switch folders,
    /// quit — so it has to work without waiting for that open.
    static func testMonitorStopsWhileASilentFolderIsBeingOpened() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        guard mkfifo(slot.path, 0o644) == 0 else {
            throw VerificationFailure("a named pipe could not stand in for a silent folder")
        }

        let monitor = NotesExternalChangeMonitor(directoryURL: folder, fileURLs: [slot]) {}
        monitor.start()
        // Let the install reach the open() on the pipe and stay there.
        try? await Task.sleep(nanoseconds: 250_000_000)
        try vexpect(monitor.isStarted, "the watch is running")

        let began = Date()
        monitor.stop()
        let elapsed = Date().timeIntervalSince(began)
        try vexpect(elapsed < 0.5, "stopping waited \(elapsed)s for a parked open()")
        try vexpect(!monitor.isStarted, "the watch is off")

        try? FileManager.default.removeItem(at: slot)
    }

    static func testMirrorFollowsTheFolderNotItsSpelling() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }

        let asOpened = "/private\(folder.path)"
        try vexpect(
            FileManager.default.fileExists(atPath: asOpened),
            "the temporary folder really is reachable through its other spelling"
        )
        try vexpectEqual(
            NotesFolderIdentity.key(for: folder.path),
            NotesFolderIdentity.key(for: asOpened),
            "one folder means one identity"
        )

        let writtenThrough = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)
        writtenThrough.mirror(text: "owed across the rename", index: 0)
        writtenThrough.settle()

        let readThrough = RecoveryStore(baseDirectory: recoveryBase).scoped(to: asOpened)
        try vexpectEqual(
            readThrough.contents(ofSlotAt: 0),
            "owed across the rename",
            "a mirror survives the folder being named differently"
        )
    }

    static func testMirrorBurst() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RecoveryStore(baseDirectory: root)
        store.mirror(text: "other note", index: 1)
        for i in 0..<500 { store.mirror(text: "before \(i)", index: 0) }
        store.discard(index: 0)
        for i in 0..<500 { store.mirror(text: "after \(i)", index: 0) }
        store.settle()
        let drafts = store.drafts()
        try vexpectEqual(drafts[0]?.map(\.text), ["after 499"], "the later draft survived cleanup")
        try vexpectEqual(drafts[1]?.map(\.text), ["other note"], "another note was unaffected")
    }

    static func testUnicodeStyling() async throws {
        let font = NSFont.systemFont(ofSize: 13)
        let prefix = String(repeating: "Заметка 👩‍💻\n", count: 15_000)
        let storage = NSTextStorage(string: prefix + "🧭 https://example.com\nnext\nlast")
        let tracker = MarkdownStylingTracker()
        storage.delegate = tracker
        _ = tracker.rangeToRestyle(in: storage.string as NSString, font: font, forcingFullPass: true)
        let start = prefix.utf16.count
        storage.replaceCharacters(in: NSRange(location: start, length: 2), with: "📍!")
        let current = storage.string as NSString
        let target = tracker.rangeToRestyle(in: current, font: font, forcingFullPass: false)
        let paragraph = current.paragraphRange(for: NSRange(location: start, length: 0))
        try vexpectEqual(target, paragraph, "emoji replacement restyles just one paragraph")
        try vexpectEqual(MarkdownStyling.linkRanges(in: current, scanning: paragraph),
                         [current.range(of: "https://example.com")], "UTF-16 link offset is absolute")
        storage.replaceCharacters(in: NSRange(location: NSMaxRange(paragraph) - 1, length: 1), with: "")
        let joined = storage.string as NSString
        try vexpectEqual(tracker.rangeToRestyle(in: joined, font: font, forcingFullPass: false),
                         joined.paragraphRange(for: NSRange(location: start, length: 0)), "joined line restyled")
    }

    static func testOverlappingOpens() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = FolderSession(readTimeout: 1_000_000_000)
        let gate = OpeningGate()
        let released = ReadResult<Bool>()
        var replies: [String] = []
        session.open({
            gate.pause()
            released.set(true)
            throw NotesFileStoreError.folderMissing
        }) { _ in replies.append("stale") }
        try await gate.waitUntilPaused()
        session.open({
            try vexpect(!Thread.isMainThread, "cloud metadata must be read off the main thread")
            return try FolderSelection(path: root.path, bookmark: nil).open()
        }) { result in
            if case .success(let opened) = result { replies.append(opened.store.folderURL.path) }
        }
        let deadline = Date().addingTimeInterval(2)
        while replies.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        gate.resume()
        while released.value == nil, Date() < deadline { try await Task.sleep(nanoseconds: 5_000_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        try vexpectEqual(replies, [root.path], "only the latest request can update the app")
    }

    static func testStylingRescansOnlyTheTouchedLine() async throws {
        let font = NSFont.systemFont(ofSize: 13)
        let original = "open https://one.example now\na line being typed" as NSString
        let tracker = MarkdownStylingTracker()

        guard let first = tracker.rangeToRestyle(in: original, font: font, forcingFullPass: false) else {
            throw VerificationFailure("a non-empty document needs a styling pass")
        }
        try vexpectEqual(first.length, original.length, "the first pass covers the whole document")

        let storage = NSTextStorage(string: original as String)
        storage.delegate = tracker
        storage.replaceCharacters(in: NSRange(location: original.length, length: 0), with: "!")
        let typed = storage.string as NSString
        guard let second = tracker.rangeToRestyle(in: typed, font: font, forcingFullPass: false) else {
            throw VerificationFailure("typing needs a styling pass")
        }
        let link = NSRange(location: 5, length: 19)  // "https://one.example"
        try vexpectEqual(second.location, original.range(of: "a line").location, "restyling starts on the edited line")
        try vexpect(second.length < typed.length, "restyling stops before the rest of the document")
        try vexpect(second.location > NSMaxRange(link), "the untouched line is not rescanned")

        let links = MarkdownStyling.linkRanges(in: typed, scanning: NSRange(location: 0, length: typed.length))
        try vexpectEqual(links.count, 1, "the URL is detected as a link")
        try vexpectEqual(MarkdownStyling.linkRanges(in: typed, scanning: second).count, 0, "the edited line holds no URL")
    }

    static func testStylingFallsBackToAFullPass() async throws {
        let font = NSFont.systemFont(ofSize: 13)
        let line = String(repeating: "a", count: MarkdownStyling.fullPassChangeThreshold + 1_000) as NSString
        let tracker = MarkdownStylingTracker()
        _ = tracker.rangeToRestyle(in: line, font: font, forcingFullPass: false)

        let rewritten = (String(repeating: "a", count: 2_500) + String(repeating: "b", count: line.length - 2_500)) as NSString
        guard let oversized = tracker.rangeToRestyle(in: rewritten, font: font, forcingFullPass: false) else {
            throw VerificationFailure("an oversized change needs a styling pass")
        }
        try vexpectEqual(oversized.length, rewritten.length, "a change bigger than a line restyles the document")

        let fontTracker = MarkdownStylingTracker()
        let short = "hello" as NSString
        _ = fontTracker.rangeToRestyle(in: short, font: font, forcingFullPass: false)
        let longer = "hello!" as NSString
        guard let afterFontChange = fontTracker.rangeToRestyle(in: longer, font: NSFont.systemFont(ofSize: 17), forcingFullPass: false) else {
            throw VerificationFailure("a font change needs a styling pass")
        }
        try vexpectEqual(afterFontChange.length, longer.length, "a new font restyles every character")

        let forced = MarkdownStylingTracker()
        _ = forced.rangeToRestyle(in: short, font: font, forcingFullPass: false)
        guard let explicit = forced.rangeToRestyle(in: longer, font: font, forcingFullPass: true) else {
            throw VerificationFailure("an explicit pass needs styling")
        }
        try vexpectEqual(explicit.length, longer.length, "a replaced buffer restyles the document")
    }

    static func testStylingDropsARemovedLink() async throws {
        let text = NSMutableAttributedString(string: "see example.com here")
        text.setAttributes(
            [.link: URL(string: "https://example.com")!, .underlineStyle: NSUnderlineStyle.single.rawValue],
            range: NSRange(location: 4, length: 11)
        )
        let storage = NSTextStorage(attributedString: text)
        let current = storage.string as NSString
        MarkdownStyling.applyStyling(
            to: storage,
            text: current,
            target: NSRange(location: 0, length: current.length),
            font: NSFont.systemFont(ofSize: 13),
            color: .labelColor
        )

        try vexpect(storage.attribute(.link, at: 4, effectiveRange: nil) == nil, "a link attribute with no URL behind it is cleared")
        try vexpect(storage.attribute(.underlineStyle, at: 4, effectiveRange: nil) == nil, "the underline goes with it")

        let withURL = "see https://example.com here" as NSString
        let restored = NSTextStorage(string: withURL as String)
        MarkdownStyling.applyStyling(
            to: restored,
            text: withURL,
            target: NSRange(location: 0, length: withURL.length),
            font: NSFont.systemFont(ofSize: 13),
            color: .labelColor
        )
        try vexpect(restored.attribute(.link, at: withURL.range(of: "https://").location, effectiveRange: nil) != nil, "a URL becomes a link")
    }

    static func testSplittingALineRestylesTheStrandedTail() async throws {
        let font = NSFont.systemFont(ofSize: 13)
        let before = "read https://example.com/docs now" as NSString
        let storage = NSTextStorage(string: before as String)
        let tracker = MarkdownStylingTracker()

        func restyle(_ text: NSString) {
            guard let target = tracker.rangeToRestyle(in: text, font: font, forcingFullPass: false) else { return }
            MarkdownStyling.applyStyling(
                to: storage,
                text: text,
                target: target,
                font: font,
                color: .labelColor
            )
        }

        storage.delegate = tracker
        restyle(before)
        let head = before.range(of: "https://").location
        try vexpect(storage.attribute(.link, at: head, effectiveRange: nil) != nil, "the whole URL starts out a link")

        // The Enter key lands inside the URL; the editor carries the attributes of that run across.
        let split = before.range(of: "/docs").location
        storage.replaceCharacters(in: NSRange(location: split, length: 0), with: "\n")
        let after = storage.string as NSString
        try vexpect(
            storage.attribute(.link, at: after.range(of: "/docs").location, effectiveRange: nil) != nil,
            "the tail keeps the link it was written with"
        )

        restyle(after)
        let tail = after.range(of: "/docs").location
        try vexpect(storage.attribute(.link, at: tail, effectiveRange: nil) == nil, "the stranded tail loses the link")
        try vexpect(storage.attribute(.underlineStyle, at: tail, effectiveRange: nil) == nil, "and the underline with it")
        try vexpect(storage.attribute(.link, at: head, effectiveRange: nil) != nil, "the line that kept a URL is still a link")
    }

    static func testFolderResolutionPrefersTheBookmark() async throws {
        let store = InMemorySettingsStore()
        let pathKey = "notesFolderPath"
        let bookmarkKey = "notesFolderBookmark"
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let picked = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: picked) }

        func resolvedPath() -> String? {
            NotesFolderResolver.folderURL(store: store, pathKey: pathKey, bookmarkKey: bookmarkKey)?.path
        }

        store.set(folder.path, forKey: pathKey)
        try vexpect(VerificationWorkspace.samePath(resolvedPath(), folder.path), "a setup with only a path still resolves")
        NotesFolderResolver.storeBookmark(for: picked, store: store, pathKey: pathKey, bookmarkKey: bookmarkKey)
        try vexpect(NotesFolderResolver.bookmarkData(for: picked) != nil, "a folder can be turned into a bookmark")
        try vexpect(VerificationWorkspace.samePath(resolvedPath(), picked.path), "the bookmark decides which folder opens")
        try vexpect(VerificationWorkspace.samePath(store.string(forKey: pathKey), picked.path), "the path follows the bookmark")

        // An unreadable bookmark must not cost the user their folder.
        store.set(folder.path, forKey: pathKey)
        store.set(Data([0x00, 0x01, 0x02]), forKey: bookmarkKey)
        try vexpect(VerificationWorkspace.samePath(resolvedPath(), folder.path), "a broken bookmark falls back to the path")

        NotesFolderResolver.storeBookmark(for: picked, store: store, pathKey: pathKey, bookmarkKey: bookmarkKey)
        store.set(folder.path, forKey: pathKey)
        try FileManager.default.removeItem(at: picked)
        try vexpect(VerificationWorkspace.samePath(resolvedPath(), folder.path), "a bookmark to a folder that is gone falls back to the path")

        store.set(nil, forKey: pathKey)
        store.set(nil, forKey: bookmarkKey)
        try vexpect(resolvedPath() == nil, "nothing stored means no folder")
    }

    static func testFolderAccessIsReleasedWithTheStore() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }

        try vexpect(!SecurityScope(url: folder, securingAccess: false).isGranted, "no request means no grant")

        do {
            // Both of these ask for a scope the system may or may not hand out for a plain path;
            // what must never happen is an unbalanced release once they go out of scope.
            let store = try NotesFileStore(url: folder, securingAccess: true)
            try store.saveSynchronously(text: "written while access was held", index: 0)
        }
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)),
            "written while access was held",
            "dropping the handle leaves the note in the folder"
        )

        let reopened = try NotesFileStore(url: folder, securingAccess: true)
        try reopened.saveSynchronously(text: "written again", index: 0)
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)),
            "written again",
            "the folder opens again after the previous handle was released"
        )
    }

    static func testFindUnicodeMatches() async throws {
        let texts = ["📍 Привет, ПРИВЕТ", "", "новый привет", "", "", "", "Привет!"]
        let matches = await NoteSearch.find("привет", in: texts)
        try vexpectEqual(matches.map(\.slot), [0, 0, 2, 6], "case-insensitive matches across all seven slots")
        try vexpectEqual(matches.first?.range, NSRange(location: 3, length: 6), "TextKit offset after emoji")
        for match in matches {
            let found = (texts[match.slot] as NSString).substring(with: match.range)
            try vexpectEqual(found.lowercased(), "привет", "the range selects exactly the matched word")
        }
        let literal = await NoteSearch.find("[x]", in: ["[x] x [ ]"])
        try vexpectEqual(literal.map(\.range), [NSRange(location: 0, length: 3)], "checklist syntax is literal")
        let empty = await NoteSearch.find("", in: texts)
        try vexpect(empty.isEmpty, "empty query has no matches")
    }

    static func testSearchNavigation() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "first hit", index: 0)
        try store.saveSynchronously(text: "👋 hit hit", index: 6)
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"))
        await model.attachFileStore(store)
        model.select(index: 6)
        model.showSearch()
        model.updateSearch("hit")
        await model.searchTask?.value
        try vexpectEqual(model.editorSelection(), NSRange(location: 3, length: 3), "starts in the current note")
        model.stepSearch(backwards: false)
        try vexpectEqual(model.editorSelection(), NSRange(location: 7, length: 3), "second hit in same note")
        model.stepSearch(backwards: false)
        try vexpectEqual(model.selectedIndex, 0, "wrapped to first note")
        model.stepSearch(backwards: true)
        try vexpectEqual(model.selectedIndex, 6, "wrapped backwards")
        model.closeSearch()
        try vexpectEqual(model.editorSelection(), NSRange(location: 7, length: 0), "returns to editing without a selection")
        try vexpectEqual(store.loadSnapshot(count: 7).map(\.text), model.slots.map { Optional($0.text) }, "search leaves disk intact")
    }

    static func testPendingSearchAndCancellation() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"))
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "other", index: 2)
        await model.attachFileStore(store)
        model.updateText("pending draft")
        model.showSearch()
        model.updateSearch("other")
        let obsolete = model.searchTask
        model.updateSearch("draft")
        await obsolete?.value
        await model.searchTask?.value
        try vexpectEqual(model.search?.current?.slot, 0, "unsaved typing is searchable")
        try vexpectEqual(model.editorSelection(), NSRange(location: 8, length: 5), "newest query wins")
        model.updateSearch("not found")
        await model.searchTask?.value
        model.stepSearch(backwards: true)
        try vexpectEqual(model.search?.matches.count, 0, "no matches")
        model.updateSearch("other")
        let closing = model.searchTask
        model.closeSearch()
        await closing?.value
        try vexpect(model.search == nil && model.selectedIndex == 0, "dismissed search cannot move to another slot")
        model.flushPendingSaveSynchronously()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "pending draft", "draft still saved")
    }

    static func testSearchRefresh() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "very long match", index: 0)
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"))
        await model.attachFileStore(store)
        model.showSearch()
        model.updateSearch("match")
        await model.searchTask?.value
        try store.saveSynchronously(text: "x", index: 0)
        try store.saveSynchronously(text: "match", index: 3)
        await model.refreshFromDisk()
        await model.searchTask?.value
        try vexpectEqual(model.search?.current?.slot, 3, "new match after external edit")
        try vexpectEqual(model.editorSelection(), NSRange(location: 0, length: 5), "removed match is not selected")
        model.select(index: 4)
        try vexpect(model.search == nil, "manual slot selection ends the search")
    }

    static func testCursorPersistence() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = InMemorySettingsStore()
        let store = try NotesFileStore(url: root)
        let recovery = root.appendingPathComponent("recovery")
        for index in 0...1 { try store.saveSynchronously(text: "same text", index: index) }
        let model = NotesViewModel(cursorPreferences: preferences, recoveryBase: recovery)
        await model.attachFileStore(store)
        model.rememberCursor(8, slot: 0, session: model.editorSession)
        model.select(index: 1)
        try vexpectEqual(model.editorSelection().location, 0, "identical text has independent positions")
        model.rememberCursor(2, slot: 1, session: model.editorSession)
        model.rememberCursor(0, slot: 0, session: model.editorSession)
        model.moveSelection(delta: -1)
        try vexpectEqual(model.editorSelection().location, 8, "inactive editor cannot overwrite another cursor")
        model.rememberCursor(4, slot: 0, session: model.editorSession)
        model.settleRecoveryForTermination()
        model.detachFileStore()
        let next = NotesViewModel(cursorPreferences: preferences, recoveryBase: recovery)
        await next.attachFileStore(store)
        try vexpectEqual(next.editorSelection().location, 4, "exit persisted last location")
        next.select(index: 1)
        try vexpectEqual(next.editorSelection().location, 2, "switch persisted second location")
    }

    static func testCursorIsolation() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folderB = root.appendingPathComponent("B")
        try FileManager.default.createDirectory(at: folderB, withIntermediateDirectories: false)
        let a = try NotesFileStore(url: root)
        let b = try NotesFileStore(url: folderB)
        for store in [a, b] { try store.saveSynchronously(text: "long enough", index: 0) }
        let model = NotesViewModel(cursorPreferences: InMemorySettingsStore(), recoveryBase: root.appendingPathComponent("drafts"))
        await model.attachFileStore(a)
        let session = model.editorSession
        model.rememberCursor(6, slot: 0, session: session)
        model.showSearch()
        model.updateSearch("long")
        await model.attachFileStore(b)
        model.rememberCursor(8, slot: 0, session: session)
        try vexpect(model.search == nil, "query cleared when switching folders")
        try vexpectEqual(model.editorSelection().location, 0, "old folder events ignored")
        await model.attachFileStore(a)
        try vexpectEqual(model.editorSelection().location, 6, "original folder restored")
        try a.saveSynchronously(text: "x", index: 0)
        await model.refreshFromDisk()
        try vexpectEqual(model.editorSelection().location, 1, "shorter note clamps the saved offset")
        let cursors = CursorPositions(preferences: nil)
        cursors.useFolder(root.path)
        cursors.remember(2, slot: 0)
        try vexpectEqual(cursors.insertionPoint(slot: 0, text: "a👩‍💻b").location, 1, "never split an emoji sequence")
    }

    static func testSearchKeys() async throws {
        func capture(_ code: UInt16, _ flags: NSEvent.ModifierFlags, searching: Bool) throws -> CapturedKey? {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                               windowNumber: 0, context: nil, characters: "а",
                                               charactersIgnoringModifiers: "а", isARepeat: false, keyCode: code)
            else { throw VerificationFailure("cannot make key event") }
            return CapturedKey(event: event, searching: searching)
        }
        try vexpectEqual(try capture(3, .command, searching: false), .find, "Cmd+F in Russian layout")
        try vexpectEqual(try capture(36, [], searching: false), nil, "Return stays in the editor")
        try vexpectEqual(try capture(36, [], searching: true), .nextMatch, "Return during search")
        try vexpectEqual(try capture(36, .shift, searching: true), .previousMatch, "Shift+Return")
        try vexpectEqual(try capture(5, [.command, .shift], searching: true), .previousMatch, "Cmd+Shift+G")
        try vexpectEqual(try capture(53, [], searching: false), nil, "Escape outside search")
        try vexpectEqual(try capture(53, [], searching: true), .dismissFind, "Escape during search")
    }

    static func testQuickAccessChoices() async throws {
        try vexpect(QuickAccessKey.disabled.chord == nil, "disabled registers no key")
        let chords = QuickAccessKey.allCases.compactMap(\.chord)
        try vexpectEqual(chords.count, 3, "three presets")
        try vexpectEqual(Set(chords.map { "\($0.key)-\($0.modifiers)" }).count, 3, "different combinations")
        try vexpect(chords.allSatisfy { $0.modifiers != 0 }, "no global bare keys")
        for key in QuickAccessKey.allCases {
            try vexpectEqual(QuickAccessKey(rawValue: key.rawValue), key, "shortcut preference round trip")
        }
    }

    static func testShortcutKeysMapToSlotMoves() async throws {
        func keyDown(_ modifiers: NSEvent.ModifierFlags, _ keyCode: UInt16, _ characters: String) throws -> NSEvent {
            guard let event = NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            ) else {
                throw VerificationFailure("the check could not build a key event")
            }
            return event
        }

        // Real arrow keys arrive with .numericPad and .function set; the shortcuts must still match.
        let arrowFlags: NSEvent.ModifierFlags = [.numericPad, .function]
        let cmdOptionLeft = try keyDown(arrowFlags.union([.command, .option]), 123, "\u{F702}")
        let cmdOptionRight = try keyDown(arrowFlags.union([.command, .option]), 124, "\u{F703}")
        let cmdLeft = try keyDown(arrowFlags.union(.command), 123, "\u{F702}")
        let cmdThree = try keyDown(.command, 20, "3")
        let cmdNine = try keyDown(.command, 24, "9")
        let cmdShiftOptionRight = try keyDown(arrowFlags.union([.command, .option, .shift]), 124, "\u{F703}")
        let plainLetter = try keyDown([], 0, "a")

        try vexpect(CapturedKey(event: cmdOptionLeft) == .left, "Cmd+Option+Left walks to the previous note")
        try vexpect(CapturedKey(event: cmdOptionRight) == .right, "Cmd+Option+Right walks to the next note")
        try vexpect(CapturedKey(event: cmdLeft) == nil, "Cmd+Left stays with the editor: start of the line")
        try vexpect(CapturedKey(event: cmdThree) == .slot(2), "Cmd+3 jumps to the third note")
        try vexpect(CapturedKey(event: cmdNine) == nil, "a digit without a note behind it is left alone")
        try vexpect(CapturedKey(event: cmdShiftOptionRight) == nil, "selection chords are not note shortcuts")
        try vexpect(CapturedKey(event: plainLetter) == nil, "plain typing reaches the editor")
    }

    static func testFolderSelectionMigration() async throws {
        let path = AppSettings.userDefaultsKey
        let bookmark = AppSettings.bookmarkKey
        let old = InMemorySettingsStore()
        let recent = InMemorySettingsStore()
        let current = InMemorySettingsStore()
        old.set("/old", forKey: path)
        old.set(Data([1, 2]), forKey: bookmark)
        recent.set("/chosen", forKey: path)
        _ = SettingsIdentityMigration.migrate(keys: [path, bookmark], from: [recent, old], to: current)
        try vexpectEqual(current.string(forKey: path), "/chosen", "most recent domain won")
        try vexpectEqual(current.data(forKey: bookmark), nil, "no unrelated bookmark imported")
        current.set("/another", forKey: path)
        _ = SettingsIdentityMigration.migrate(keys: [path, bookmark], from: [old], to: current)
        try vexpectEqual(current.data(forKey: bookmark), nil, "path-only choice survived a relaunch")
        let empty = InMemorySettingsStore()
        _ = SettingsIdentityMigration.migrate(keys: [path, bookmark], from: [old], to: empty)
        try vexpectEqual(empty.data(forKey: bookmark), Data([1, 2]), "a matching grant still migrates")
    }

    static func testOutdatedTimeout() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"), readTimeout: 250_000_000)
        let store = try NotesFileStore(url: root)
        await model.attachFileStore(store)
        let gate = OpeningGate()
        model.folderSession.snapshotReader = { _, count in
            gate.pause()
            return Array(repeating: .missing, count: count)
        }
        let slow = Task { await model.refreshFromDisk() }
        try await gate.waitUntilPaused()
        model.folderSession.snapshotReader = { $0.loadSnapshot(count: $1) }
        await model.refreshFromDisk()
        await slow.value
        try vexpect(!model.isFolderStalled, "an older timeout did not suspend the folder")
        await model.refreshFromDisk()
        gate.resume()
        try vexpect(!model.isFolderStalled, "an obsolete request did not park a healthy folder")
        model.updateText("still saving")
        model.flushPendingSaveSynchronously()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "still saving", "writes remain enabled")
    }

    static func testSettingsSurviveABundleIdentifierChange() async throws {
        let legacy = InMemorySettingsStore()
        let current = InMemorySettingsStore()
        legacy.set("/Users/someone/notes", forKey: "notesFolderPath")
        legacy.set(0.15, forKey: "backgroundOpacity")
        legacy.set(true, forKey: "launchAtLoginEnabled")

        let moved = SettingsIdentityMigration.migrate(
            keys: ["notesFolderPath", "backgroundOpacity", "blurMaterial"],
            from: [legacy],
            to: current
        )
        try vexpectEqual(moved.count, 2, "only the settings that exist are moved")
        try vexpectEqual(current.string(forKey: "notesFolderPath"), "/Users/someone/notes", "the notes folder survives the move")
        try vexpect(current.object(forKey: "blurMaterial") == nil, "a setting nobody saved stays absent")

        // A choice made after the move must not be undone by the next launch.
        current.set(0.9, forKey: "backgroundOpacity")
        let again = SettingsIdentityMigration.migrate(
            keys: ["notesFolderPath", "backgroundOpacity"],
            from: [legacy],
            to: current
        )
        try vexpectEqual(again, [], "a second pass moves nothing")
        try vexpectEqual(current.object(forKey: "backgroundOpacity") as? Double, 0.9, "the newer value wins")
    }

    static func testUnreadableSlotFileIsNotAnEmptyNote() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "readable".write(to: VerificationWorkspace.slotURL(folder, 0), atomically: true, encoding: .utf8)
        // Not valid UTF-8: the file is there, the text is not recoverable by this reader.
        try Data([0xFF, 0xFE, 0x80]).write(to: VerificationWorkspace.slotURL(folder, 1))
        // A directory squatting on the name holds no note and cannot be replaced by a write either.
        try FileManager.default.createDirectory(at: VerificationWorkspace.slotURL(folder, 2), withIntermediateDirectories: true)

        let store = try NotesFileStore(path: folder.path)
        try vexpectEqual(
            store.loadSnapshot(count: 4),
            [.text("readable"), .unreadable, .missing, .missing],
            "a file that exists but will not read is never mistaken for an absent one"
        )
    }

    static func testUnreadableSlotIsNeverOverwritten() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let original = Data([0xFF, 0xFE, 0x80])
        let unreadableSlot = VerificationWorkspace.slotURL(folder, 1)
        try "fine".write(to: VerificationWorkspace.slotURL(folder, 0), atomically: true, encoding: .utf8)
        try original.write(to: unreadableSlot)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        var reported: [Int] = []
        viewModel.folderUnreadableHandler = { reported = $0 }
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        try vexpectEqual(reported, [1], "the unreadable slot is reported")

        viewModel.select(index: 1)
        viewModel.updateText("typed over a file nobody could read")
        try await Task.sleep(nanoseconds: 1_000_000_000)   // outlast the debounce
        await viewModel.flushPendingSaves()

        try vexpectEqual(try Data(contentsOf: unreadableSlot), original, "the unreadable file was not replaced")
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)
        try vexpectEqual(
            mirrors.contents(ofSlotAt: 1),
            "typed over a file nobody could read",
            "what was typed is still kept outside the folder"
        )

        // Once the file is readable again, a session that opens the folder shows it, not a blank note.
        try "repaired".write(to: unreadableSlot, atomically: true, encoding: .utf8)
        let nextRecoveryBase = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: nextRecoveryBase) }
        let next = NotesViewModel(recoveryBase: nextRecoveryBase)
        var reportedAgain: [Int] = []
        next.folderUnreadableHandler = { reportedAgain = $0 }
        await next.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpectEqual(reportedAgain, [], "a readable folder opens normally")
        try vexpectEqual(next.slots[1].text, "repaired", "the repaired note is shown as it is")
    }

    static func testStalledFolderSwitchDoesNotCopyNotesAcross() async throws {
        let folderA = try VerificationWorkspace.makeFolder()
        let folderB = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slotA = VerificationWorkspace.slotURL(folderA, 0)
        let slotB = VerificationWorkspace.slotURL(folderB, 0)
        try "notes of A".write(to: slotA, atomically: true, encoding: .utf8)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase, readTimeout: 200_000_000)
        var stalls = 0
        viewModel.folderStalledHandler = { stalls += 1 }
        await viewModel.attachFileStore(try NotesFileStore(path: folderA.path))
        try vexpectEqual(viewModel.slots[0].text, "notes of A", "folder A is open")

        // Folder B does not answer: its first read outlasts the deadline, as a permission stall does.
        try "notes of B".write(to: slotB, atomically: true, encoding: .utf8)
        let answeredLate = ReadResult<Bool>()
        viewModel.folderSession.snapshotReader = { store, count in
            if answeredLate.value == nil {
                answeredLate.set(true)
                Thread.sleep(forTimeInterval: 0.8)
            }
            return store.loadSnapshot(count: count)
        }
        await viewModel.attachFileStore(try NotesFileStore(path: folderB.path))
        try vexpectEqual(stalls, 1, "the silent folder is reported as stalled")
        try vexpectEqual(viewModel.slots[0].text, "", "A's notes are not left standing in front of folder B")

        // Access arrives: the parked read answers, and the folder is opened again.
        var reopened = false
        viewModel.folderAnsweredHandler = { reopened = true }
        let lateDeadline = Date().addingTimeInterval(3)
        while !reopened, Date() < lateDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try vexpect(reopened, "the parked read answered once access arrived")
        await viewModel.attachFileStore(try NotesFileStore(path: folderB.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(viewModel.slots[0].text, "notes of B", "folder B shows its own notes")
        try vexpectEqual(try VerificationWorkspace.read(slotB), "notes of B", "A's notes were not written into folder B")
        try vexpectEqual(try VerificationWorkspace.read(slotA), "notes of A", "folder A is untouched")
    }

    static func testRetryAfterUnreadableOffersInsteadOfOverwriting() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let readableSlot = VerificationWorkspace.slotURL(folder, 0)
        let unreadableSlot = VerificationWorkspace.slotURL(folder, 1)
        try "the real note".write(to: readableSlot, atomically: true, encoding: .utf8)
        try Data([0xFF, 0xFE, 0x80]).write(to: unreadableSlot)
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        var reported: [Int] = []
        viewModel.folderUnreadableHandler = { reported = $0 }
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        try vexpectEqual(reported, [1], "the folder stayed closed")
        try vexpectEqual(viewModel.slots[0].text, "", "the real note never loaded")

        // The user types into slots that look empty: one holds a note on disk, one really is empty.
        viewModel.updateText("typed over what looked empty")
        viewModel.select(index: 2)
        viewModel.updateText("typed into an empty slot")
        try vexpectEqual(VerificationWorkspace.waitForMirror(mirrors, index: 0), "typed over what looked empty", "slot 1 mirrored")
        try vexpectEqual(VerificationWorkspace.waitForMirror(mirrors, index: 2), "typed into an empty slot", "slot 3 mirrored")

        // Sync delivers the file and the user presses "Повторить" on the same session.
        try "repaired".write(to: unreadableSlot, atomically: true, encoding: .utf8)
        reported = []
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(reported, [], "the folder opens once every slot reads")
        try vexpectEqual(try VerificationWorkspace.read(readableSlot), "the real note", "the note on disk was not overwritten")
        try vexpectEqual(viewModel.slots[0].text, "the real note", "the note shows what the folder holds")
        try vexpectEqual(viewModel.slots[1].text, "repaired", "the repaired note is shown")
        try vexpectEqual(
            viewModel.recoveryOffers,
            [RecoveryOffer(index: 0, text: "typed over what looked empty")],
            "the typed text is offered back, not lost and not applied"
        )
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 2)),
            "typed into an empty slot",
            "text typed into a slot that is empty on disk still reaches the folder"
        )

        // Accepting is the user's decision to replace the note.
        guard let offer = viewModel.recoveryOffers.first else { throw VerificationFailure("no offer to accept") }
        viewModel.acceptRecovery(offer)
        await viewModel.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(readableSlot), "typed over what looked empty", "accepted text reaches the folder")
    }

    static func testStalledSwitchAfterDetachDoesNotCopyNotesAcross() async throws {
        let folderA = try VerificationWorkspace.makeFolder()
        let folderB = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folderA)
            try? FileManager.default.removeItem(at: folderB)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slotA = VerificationWorkspace.slotURL(folderA, 0)
        let slotB = VerificationWorkspace.slotURL(folderB, 0)
        try "notes of A".write(to: slotA, atomically: true, encoding: .utf8)
        try "notes of B".write(to: slotB, atomically: true, encoding: .utf8)
        let mirrorsB = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folderB.path)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase, readTimeout: 200_000_000)
        await viewModel.attachFileStore(try NotesFileStore(path: folderA.path))
        try vexpectEqual(viewModel.slots[0].text, "notes of A", "folder A is open")

        // What the app does when the configured folder cannot be opened at all.
        viewModel.detachFileStore()

        let answeredLate = ReadResult<Bool>()
        viewModel.folderSession.snapshotReader = { store, count in
            if answeredLate.value == nil {
                answeredLate.set(true)
                Thread.sleep(forTimeInterval: 0.8)
            }
            return store.loadSnapshot(count: count)
        }
        var stalls = 0
        viewModel.folderStalledHandler = { stalls += 1 }
        await viewModel.attachFileStore(try NotesFileStore(path: folderB.path))
        try vexpectEqual(stalls, 1, "folder B is reported as stalled")
        try vexpectEqual(viewModel.slots[0].text, "", "A's notes are not shown in front of folder B")

        viewModel.updateText("typed while B was silent")
        try vexpectEqual(VerificationWorkspace.waitForMirror(mirrorsB, index: 0), "typed while B was silent", "typing is kept")

        var reopened = false
        viewModel.folderAnsweredHandler = { reopened = true }
        let lateDeadline = Date().addingTimeInterval(3)
        while !reopened, Date() < lateDeadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try vexpect(reopened, "the parked read answered once access arrived")
        await viewModel.attachFileStore(try NotesFileStore(path: folderB.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(slotB), "notes of B", "B's note was not overwritten")
        try vexpectEqual(try VerificationWorkspace.read(slotA), "notes of A", "folder A is untouched")
        try vexpectEqual(viewModel.slots[0].text, "notes of B", "folder B shows its own note")
        try vexpectEqual(
            viewModel.recoveryOffers,
            [RecoveryOffer(index: 0, text: "typed while B was silent")],
            "what was typed during the stall is offered back"
        )
    }

    static func testDetachedFolderReturnsWithItsOwnContent() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("saved before the detach")
        await viewModel.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(slot), "saved before the detach", "the save landed")

        viewModel.detachFileStore()
        try "edited elsewhere while detached".write(to: slot, atomically: true, encoding: .utf8)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(viewModel.slots[0].text, "edited elsewhere while detached", "the folder's own content wins")
        try vexpectEqual(try VerificationWorkspace.read(slot), "edited elsewhere while detached", "the external edit was not overwritten")
    }

    static func testNoteGoingUnreadableWhileOpenStopsWrites() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let firstSlot = VerificationWorkspace.slotURL(folder, 0)
        let secondSlot = VerificationWorkspace.slotURL(folder, 1)
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        var reported: [Int] = []
        viewModel.folderUnreadableHandler = { reported = $0 }
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("saved while the folder was healthy")
        await viewModel.flushPendingSaves()

        // Another tool leaves the second note in a state this app cannot read.
        let corrupted = Data([0xFF, 0xFE, 0x80])
        try corrupted.write(to: secondSlot)
        await viewModel.refreshFromDisk()
        try vexpectEqual(reported, [1], "the unreadable note is reported")

        viewModel.select(index: 1)
        viewModel.updateText("edited after the file went bad")
        try await Task.sleep(nanoseconds: 1_000_000_000)   // outlast the debounce
        await viewModel.flushPendingSaves()
        try vexpectEqual(try Data(contentsOf: secondSlot), corrupted, "the unreadable file was not replaced")
        try vexpectEqual(VerificationWorkspace.waitForMirror(mirrors, index: 1), "edited after the file went bad", "the edit is kept")

        // The file is repaired and the user retries on the same session.
        try "repaired by hand".write(to: secondSlot, atomically: true, encoding: .utf8)
        reported = []
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(reported, [], "the folder opens again")
        try vexpectEqual(try VerificationWorkspace.read(secondSlot), "repaired by hand", "the repair was not overwritten")
        try vexpectEqual(viewModel.slots[1].text, "repaired by hand", "the repaired note is shown")
        try vexpectEqual(
            viewModel.recoveryOffers,
            [RecoveryOffer(index: 1, text: "edited after the file went bad")],
            "the edit is offered back"
        )
        try vexpectEqual(try VerificationWorkspace.read(firstSlot), "saved while the folder was healthy", "the healthy note is intact")
        try vexpectEqual(viewModel.slots[0].text, "saved while the folder was healthy", "and still shown")
    }

    static func testTypingElsewhereKeepsAnotherSlotsRetry() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let firstSlot = VerificationWorkspace.slotURL(folder, 0)
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        try VerificationWorkspace.blockSlot(firstSlot)
        viewModel.updateText("first note, waiting for its retry")
        await viewModel.flushPendingSaves()
        try vexpect(viewModel.isSaveFailing, "the first note's write failed and is being retried")

        // The user moves on and types in another note while the first one is still owed.
        viewModel.select(index: 1)
        viewModel.updateText("second note")
        await viewModel.flushPendingSaves()
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 1)),
            "second note",
            "the second note is written"
        )

        try FileManager.default.removeItem(at: firstSlot)
        // The atomic file replacement precedes the main actor's save confirmation.
        let deadline = ContinuousClock.now + .seconds(8)
        while ContinuousClock.now < deadline {
            if !viewModel.isSaveFailing,
               (try? VerificationWorkspace.read(firstSlot)) == "first note, waiting for its retry" { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try vexpectEqual(
            try VerificationWorkspace.read(firstSlot),
            "first note, waiting for its retry",
            "the first note's retry survived the typing in another note"
        )
        try vexpect(!viewModel.isSaveFailing, "no write is failing any more")
    }

    static func testDeniedReadBlocksSave() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try NotesFileStore(url: folder)
        let slot = store.fileURL(for: 0)
        try "original".write(to: slot, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: slot.path)
        try vexpectEqual(store.loadSnapshot(count: 1), [.unreadable], "read permission was denied")
        do {
            try await store.save(text: "would replace it", index: 0)
            throw VerificationFailure("save replaced a file without read permission")
        } catch NotesFileStoreError.slotUnreadable {}
        try vexpectEqual(store.saveBeforeExit([0: "at quit"], timeout: 2), [], "quit refused the write too")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: slot.path)
        try vexpectEqual(try VerificationWorkspace.read(slot), "original", "original bytes survived")
    }

    /// Pause a worker at a known step. The main actor stays available for editor events.
    private final class OpeningGate: Sendable {
        private let entered = ReadResult<Bool>()
        private let release = DispatchSemaphore(value: 0)

        func pause() {
            entered.set(true)
            _ = release.wait(timeout: .now() + 5)
        }

        func resume() { release.signal() }

        func waitUntilPaused() async throws {
            let deadline = Date().addingTimeInterval(3)
            while entered.value == nil, Date() < deadline {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            try vexpect(entered.value == true, "opening did not reach the expected step")
        }
    }

    static func testOldRefreshCannotUndoNewerRead() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"))
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "original", index: 0)
        await model.attachFileStore(store)
        let gate = OpeningGate()
        model.folderSession.snapshotReader = { store, count in
            let snapshot = store.loadSnapshot(count: count)
            gate.pause()
            return snapshot
        }
        let older = Task { await model.refreshFromDisk() }
        try await gate.waitUntilPaused()
        try store.saveSynchronously(text: "external", index: 0)
        model.folderSession.snapshotReader = { $0.loadSnapshot(count: $1) }
        await model.refreshFromDisk()
        gate.resume()
        await older.value
        try vexpectEqual(model.slots[0].text, "external", "late read undid the newer refresh")
    }

    static func testSymlinkDraftScope() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("real")
        let alias = root.appendingPathComponent("shortcut")
        let base = root.appendingPathComponent("recovery")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: folder)
        let direct = RecoveryStore(baseDirectory: base, scopingTo: folder.path)
        let linked = RecoveryStore(baseDirectory: base, scopingTo: alias.path)
        linked.mirror(text: "new", index: 0)
        linked.settle()
        try vexpectEqual(direct.contents(ofSlotAt: 0), "new", "opening directly saw the alias draft")
        // A 0.6.1 mirror used the alias name with the canonical path's digest.
        let digest = direct.directoryURL.lastPathComponent.suffix(12)
        let old = base.appendingPathComponent("shortcut-\(digest)")
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try "older".write(to: old.appendingPathComponent("slot2.md"), atomically: true, encoding: .utf8)
        let reopened = RecoveryStore(baseDirectory: base, scopingTo: folder.path)
        try vexpectEqual(reopened.contents(ofSlotAt: 1), "older", "0.6.1 scope was also discovered")
    }

    static func testResolvedMigrationDoesNotRepeat() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("legacy")
        let current = root.appendingPathComponent("current")
        let old = RecoveryStore(baseDirectory: legacy, scopingTo: root.path)
        let newer = RecoveryStore(baseDirectory: current, scopingTo: root.path)
        let oldFile = old.directoryURL.appendingPathComponent("slot1.md")
        try "stale".write(to: oldFile, atomically: true, encoding: .utf8)
        let newFile = newer.directoryURL.appendingPathComponent("slot1.md")
        try "new".write(to: newFile, atomically: true, encoding: .utf8)
        RecoveryStore.adoptLegacyDirectory(legacy: legacy, current: current)
        try vexpectEqual(newer.contents(ofSlotAt: 0), "new", "kept current version")
        try FileManager.default.removeItem(at: newFile)
        RecoveryStore.adoptLegacyDirectory(legacy: legacy, current: current)
        try vexpectEqual(newer.contents(ofSlotAt: 0), nil, "resolved draft did not come back")
    }

    static func testDeclineDuringSlotCreation() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "original", index: 0)
        let model = NotesViewModel(recoveryBase: root.appendingPathComponent("recovery"))
        let gate = OpeningGate()
        model.folderSession.slotFileCreator = { store, count in
            gate.pause()
            store.ensureSlotFiles(count: count)
        }
        let opening = Task { await model.attachFileStore(store) }
        try await gate.waitUntilPaused()
        model.updateText("draft")
        gate.resume()
        await opening.value
        guard let offer = model.recoveryOffers.first else { throw VerificationFailure("missing draft") }
        model.declineRecovery(offer)
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "original", "no queued write after decline")
        try vexpectEqual(model.slots[0].text, "original", "the editor agrees with the folder")
    }

    static func testSwitchFromUnloadedFolder() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("recovery")
        let folderA = root.appendingPathComponent("A")
        let folderB = root.appendingPathComponent("B")
        for url in [folderA, folderB] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let model = NotesViewModel(recoveryBase: base, readTimeout: 300_000_000)
        let first = OpeningGate()
        let second = OpeningGate()
        model.folderSession.snapshotReader = { store, count in
            if store.folderURL == folderA { first.pause() } else { second.pause() }
            return store.loadSnapshot(count: count)
        }
        await model.attachFileStore(try NotesFileStore(url: folderA))
        first.resume()
        try vexpect(model.isFolderStalled, "A never finished loading")
        model.updateText("private to A")
        let storeB = try NotesFileStore(url: folderB)
        let opening = Task { await model.attachFileStore(storeB) }
        try await second.waitUntilPaused()
        model.updateText(model.slots[0].text + "B")
        second.resume()
        await opening.value
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(storeB.fileURL(for: 0)), "B", "B got only its own typing")
        let a = RecoveryStore(baseDirectory: base, scopingTo: folderA.path)
        try vexpectEqual(a.contents(ofSlotAt: 0), "private to A", "A kept its own draft")
    }

    static func testTwoDraftsSurviveRestart() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("recovery")
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "original", index: 0)
        let old = RecoveryStore(baseDirectory: base, scopingTo: root.path)
        // The on-disk format used by 0.6.
        try "older draft".write(to: old.directoryURL.appendingPathComponent("slot1.md"), atomically: true, encoding: .utf8)
        let model = NotesViewModel(recoveryBase: base)
        let gate = OpeningGate()
        model.folderSession.snapshotReader = { store, count in
            gate.pause()
            return store.loadSnapshot(count: count)
        }
        let opening = Task { await model.attachFileStore(store) }
        try await gate.waitUntilPaused()
        model.updateText("new")
        model.updateText("new draft")
        model.settleRecoveryForTermination()
        model.suspendFileStore()
        gate.resume()
        await opening.value

        let next = NotesViewModel(recoveryBase: base)
        await next.attachFileStore(store)
        try vexpectEqual(next.recoveryOffers.map { $0.text }.sorted(), ["new draft", "older draft"], "both drafts survived")
        try vexpectEqual(next.slots[0].text, "original", "neither draft applied automatically")
        guard let older = next.recoveryOffers.first(where: { $0.text == "older draft" }) else {
            throw VerificationFailure("the older draft could not be selected")
        }
        next.acceptRecovery(older)
        await next.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "older draft", "the chosen version won")
        try vexpectEqual(old.contents(ofSlotAt: 0), nil, "resolved drafts cleared after confirmation")
    }

    static func testDeclineCompetingDrafts() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("recovery")
        let store = try NotesFileStore(url: root)
        let prior = RecoveryStore(baseDirectory: base, scopingTo: root.path)
        prior.mirror(text: "previous", index: 0)
        prior.mirror(text: "another note", index: 1)
        prior.settle()
        let unrelated = prior.directoryURL.appendingPathComponent("slot1-other.md")
        try "keep".write(to: unrelated, atomically: true, encoding: .utf8)

        let model = NotesViewModel(recoveryBase: base)
        let gate = OpeningGate()
        model.folderSession.snapshotReader = { store, count in
            gate.pause()
            return store.loadSnapshot(count: count)
        }
        let opening = Task { await model.attachFileStore(store) }
        try await gate.waitUntilPaused()
        model.updateText("current")
        gate.resume()
        await opening.value
        let versions = model.recoveryOffers.filter { $0.index == 0 }
        try vexpectEqual(versions.map(\.text).sorted(), ["current", "previous"], "both versions require a choice")
        model.declineRecovery(versions[0])
        model.acceptRecovery(versions[1]) // a stale action cannot undo the decision
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "", "the empty note was kept")
        try vexpectEqual(prior.contents(ofSlotAt: 0), nil, "both rejected versions were retired")
        try vexpectEqual(prior.contents(ofSlotAt: 1), "another note", "the other draft remains")
        try vexpectEqual(try VerificationWorkspace.read(unrelated), "keep", "unrelated file left alone")
        try vexpectEqual(model.recoveryOffers, [RecoveryOffer(index: 1, text: "another note")], "other offer remains")
    }

    static func testQuitDuringSlotCreation() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let base = root.appendingPathComponent("recovery")
        let store = try NotesFileStore(url: root)
        try store.saveSynchronously(text: "original", index: 0)
        let model = NotesViewModel(recoveryBase: base)
        let gate = OpeningGate()
        model.folderSession.slotFileCreator = { _, _ in gate.pause() }
        let opening = Task { await model.attachFileStore(store) }
        try await gate.waitUntilPaused()
        model.updateText("early draft")
        model.settleRecoveryForTermination()
        model.flushPendingSaveSynchronously()
        model.settleRecoveryForTermination()
        model.suspendFileStore()
        gate.resume()
        await opening.value
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "original", "quit did not overwrite the note")
        let next = NotesViewModel(recoveryBase: base)
        await next.attachFileStore(store)
        try vexpectEqual(next.recoveryOffers, [RecoveryOffer(index: 0, text: "early draft")], "the draft is recoverable")
    }

    static func testWriteRefusesAnUnreadableSlot() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        let unreadable = Data([0xFF, 0xFE, 0x80])
        try unreadable.write(to: slot)
        let store = try NotesFileStore(path: folder.path)

        do {
            try await store.save(text: "would replace it", index: 0)
            throw VerificationFailure("a write over an unreadable note should have been refused")
        } catch NotesFileStoreError.slotUnreadable {
            // Expected.
        }
        try vexpectEqual(try Data(contentsOf: slot), unreadable, "the unreadable note is still on disk")

        try await store.save(text: "a fresh note", index: 1)
        try vexpectEqual(try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 1)), "a fresh note", "other notes still write")
    }

    static func testSlowSnapshotDoesNotUndoALandedWrite() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        try "before".write(to: slot, atomically: true, encoding: .utf8)
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        // A read that takes its snapshot at once but answers late, as a busy provider does.
        viewModel.folderSession.snapshotReader = { store, count in
            let snapshot = store.loadSnapshot(count: count)
            Thread.sleep(forTimeInterval: 0.9)
            return snapshot
        }
        viewModel.updateText("after")
        await viewModel.refreshFromDisk()   // the debounced write lands while this read is out
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(slot), "after", "the write landed")
        try vexpectEqual(viewModel.slots[0].text, "after", "the late snapshot did not put the old text back")
    }

    static func testQuittingDoesNotWaitOnAStalledWrite() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let mirrors = RecoveryStore(baseDirectory: recoveryBase).scoped(to: folder.path)
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        // The provider parks a write: the folder's queue is held for longer than the app may wait.
        let parked = FileWriteQueue.shared(for: folder)
        Task.detached { try? await parked.perform { Thread.sleep(forTimeInterval: 2) } }
        try await Task.sleep(nanoseconds: 100_000_000)

        viewModel.updateText("typed just before quitting")
        let began = Date()
        viewModel.flushPendingSaveSynchronously(timeout: 0.3)
        let elapsed = Date().timeIntervalSince(began)
        viewModel.settleRecoveryForTermination()

        try vexpect(elapsed < 1, "quitting waited \(elapsed)s on a folder that did not answer")
        try vexpectEqual(mirrors.contents(ofSlotAt: 0), "typed just before quitting", "the text is kept for the next launch")
    }

    static func testTypingDuringTheFirstReadIsNotWritten() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        try "the note on disk".write(to: slot, atomically: true, encoding: .utf8)

        // A synced folder that takes longer to read than the editor's debounce.
        let viewModel = NotesViewModel(recoveryBase: recoveryBase, readTimeout: 3_000_000_000)
        viewModel.folderSession.snapshotReader = { store, count in
            Thread.sleep(forTimeInterval: 0.9)
            return store.loadSnapshot(count: count)
        }
        let store = try NotesFileStore(path: folder.path)
        let opening = Task { await viewModel.attachFileStore(store) }
        try await Task.sleep(nanoseconds: 100_000_000)
        viewModel.updateText("typed before the note had loaded")
        try await Task.sleep(nanoseconds: 600_000_000)   // the debounce runs out while the read is out

        try vexpectEqual(try VerificationWorkspace.read(slot), "the note on disk", "nothing was written while the folder was being read")

        await opening.value
        await viewModel.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(slot), "the note on disk", "the unread note was not replaced")
        try vexpectEqual(viewModel.slots[0].text, "the note on disk", "the note shows what the folder holds")
        try vexpectEqual(
            viewModel.recoveryOffers,
            [RecoveryOffer(index: 0, text: "typed before the note had loaded")],
            "what was typed is offered back"
        )
    }

    static func testRepickingTheFolderKeepsNewerDiskContent() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("written here")
        await viewModel.flushPendingSaves()

        // Another Mac updates the note, and the user re-picks the folder before any refresh ran.
        try "updated on another Mac".write(to: slot, atomically: true, encoding: .utf8)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(try VerificationWorkspace.read(slot), "updated on another Mac", "the newer note was not overwritten")
        try vexpectEqual(viewModel.slots[0].text, "updated on another Mac", "and it is what the note shows")
    }

    static func testRefreshAppliesSettledSlotsWhileTyping() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        try "edited on another Mac".write(to: VerificationWorkspace.slotURL(folder, 1), atomically: true, encoding: .utf8)
        viewModel.folderSession.snapshotReader = { store, count in
            let snapshot = store.loadSnapshot(count: count)
            Thread.sleep(forTimeInterval: 0.5)
            return snapshot
        }
        let refreshing = Task { await viewModel.refreshFromDisk() }
        try await Task.sleep(nanoseconds: 100_000_000)
        viewModel.updateText("typing in the first note")   // lands while the read is out
        await refreshing.value

        try vexpectEqual(viewModel.slots[1].text, "edited on another Mac", "the other note's external edit is shown")
        try vexpectEqual(viewModel.slots[0].text, "typing in the first note", "the typing is untouched")
    }

    static func testChecklistToggleKeepsTheLine() async throws {
        try vexpectEqual(Checklist.toggled("- [ ] buy milk\n"), "- [x] buy milk\n", "an open item is checked")
        try vexpectEqual(Checklist.toggled("- [x] buy milk"), "- [ ] buy milk", "a checked item is opened")
        try vexpectEqual(Checklist.toggled("- [X] buy milk"), "- [ ] buy milk", "an upper-case mark counts as checked")
        try vexpectEqual(Checklist.toggled("    - [ ] nested\n"), "    - [x] nested\n", "indentation is kept")
        try vexpectEqual(Checklist.toggled("  - plain bullet\n"), "  - [ ] plain bullet\n", "a bullet becomes an item in place")
        try vexpectEqual(Checklist.toggled("* star bullet"), "- [ ] star bullet", "other bullet marks become items too")
        try vexpectEqual(Checklist.toggled("just text"), "- [ ] just text", "plain text becomes an item")
        try vexpectEqual(
            Checklist.toggled("- [ ] mentions - [ ] inside"),
            "- [x] mentions - [ ] inside",
            "only the leading marker changes, not text that looks like one"
        )
    }

    static func testChecklistBoxIsTheOnlyTarget() async throws {
        try vexpectEqual(Checklist.boxRange(in: "- [ ] item"), NSRange(location: 2, length: 3), "the box of an item")
        try vexpectEqual(Checklist.boxRange(in: "\t- [x] item"), NSRange(location: 3, length: 3), "the box of an indented item")
        try vexpect(Checklist.boxRange(in: "- plain bullet") == nil, "a bullet has no box")
        try vexpect(Checklist.boxRange(in: "text - [ ] later") == nil, "a marker mid-line is not a box")
        try vexpect(!NSLocationInRange(5, Checklist.boxRange(in: "- [ ] item")!), "the space before the text is a caret spot")
    }

    static func testLateAnswerReopensTheFolder() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        try "on the folder".write(to: VerificationWorkspace.slotURL(folder, 0), atomically: true, encoding: .utf8)

        let viewModel = NotesViewModel(recoveryBase: recoveryBase, readTimeout: 200_000_000)
        let reads = ReadResult<Bool>()          // set by the first read, i.e. "it was asked once"
        let secondRead = ReadResult<Bool>()
        viewModel.folderSession.snapshotReader = { store, count in
            if reads.value == nil {
                reads.set(true)
                Thread.sleep(forTimeInterval: 0.7)   // the permission prompt, answered late
            } else {
                secondRead.set(true)
            }
            return store.loadSnapshot(count: count)
        }
        var answered = 0
        viewModel.folderAnsweredHandler = { answered += 1 }
        let store = try NotesFileStore(path: folder.path)

        await viewModel.attachFileStore(store)
        try vexpect(viewModel.slots[0].text.isEmpty, "the folder stalled")

        // The user presses "Проверить" while the first read is still parked.
        await viewModel.attachFileStore(store)
        try vexpect(secondRead.value == nil, "no second read is parked next to the first")

        let deadline = Date().addingTimeInterval(3)
        while answered == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        try vexpectEqual(answered, 1, "the late answer asks for the folder to be opened again")

        await viewModel.attachFileStore(store)
        try vexpectEqual(viewModel.slots[0].text, "on the folder", "and opening it now works")
    }

    static func testParkedWriteIsShownAsNotSaved() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let viewModel = NotesViewModel(recoveryBase: recoveryBase, writeStallTimeout: 300_000_000)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))

        let parked = FileWriteQueue.shared(for: folder)
        Task.detached { try? await parked.perform { Thread.sleep(forTimeInterval: 1.5) } }
        try await Task.sleep(nanoseconds: 50_000_000)

        viewModel.updateText("waiting behind a parked write")
        try await Task.sleep(nanoseconds: 1_000_000_000)   // debounce + stall timeout, queue still held
        try vexpect(viewModel.isSaveFailing, "the note is shown as not saved while the folder sits on it")

        await viewModel.flushPendingSaves()
        try vexpect(!viewModel.isSaveFailing, "and as saved once the write lands")
        try vexpectEqual(
            try VerificationWorkspace.read(VerificationWorkspace.slotURL(folder, 0)),
            "waiting behind a parked write",
            "the write landed"
        )
    }

    static func testEmptiedNoteIsNotResurrected() async throws {
        let folder = try VerificationWorkspace.makeFolder()
        let recoveryBase = try VerificationWorkspace.makeFolder()
        defer {
            try? FileManager.default.removeItem(at: folder)
            try? FileManager.default.removeItem(at: recoveryBase)
        }
        let slot = VerificationWorkspace.slotURL(folder, 0)
        let viewModel = NotesViewModel(recoveryBase: recoveryBase)
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        viewModel.updateText("to be deleted")
        await viewModel.flushPendingSaves()

        viewModel.suspendFileStore()      // the folder goes away for a moment
        viewModel.updateText("")          // and the user empties the note meanwhile
        await viewModel.attachFileStore(try NotesFileStore(path: folder.path))
        await viewModel.flushPendingSaves()

        try vexpectEqual(viewModel.slots[0].text, "", "the note stays empty")
        try vexpectEqual(try VerificationWorkspace.read(slot), "", "and the folder is told so")
    }

    static func testRecoveryDirectoryFollowsTheRename() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = root.appendingPathComponent("TotClone/recovery", isDirectory: true)
        let current = root.appendingPathComponent("NoteObs/recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        try "owed text".write(to: legacy.appendingPathComponent("slot1.md"), atomically: true, encoding: .utf8)

        try vexpectEqual(RecoveryStore.adoptLegacyDirectory(legacy: legacy, current: current), 1, "the old directory is carried over")
        try vexpectEqual(
            try VerificationWorkspace.read(current.appendingPathComponent("slot1.md")),
            "owed text",
            "the unwritten text arrives intact"
        )
        try vexpect(!FileManager.default.fileExists(atPath: legacy.path), "nothing is left behind to be offered twice")

        // The new tree already exists — a NoteObs build ran once — and the old one still owes text.
        let legacyScope = legacy.appendingPathComponent("notes-abc", isDirectory: true)
        let currentScope = current.appendingPathComponent("notes-abc", isDirectory: true)
        try FileManager.default.createDirectory(at: legacyScope, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: currentScope, withIntermediateDirectories: true)
        try "stale".write(to: legacy.appendingPathComponent("slot1.md"), atomically: true, encoding: .utf8)
        try "owed in the old tree".write(to: legacyScope.appendingPathComponent("slot2.md"), atomically: true, encoding: .utf8)
        try "newer in the new tree".write(to: currentScope.appendingPathComponent("slot1.md"), atomically: true, encoding: .utf8)

        try vexpectEqual(
            RecoveryStore.adoptLegacyDirectory(legacy: legacy, current: current),
            1,
            "a mirror the new tree lacks is moved even though the tree exists"
        )
        try vexpectEqual(
            try VerificationWorkspace.read(currentScope.appendingPathComponent("slot2.md")),
            "owed in the old tree",
            "the owed text lands in the same folder scope"
        )
        try vexpectEqual(
            try VerificationWorkspace.read(currentScope.appendingPathComponent("slot1.md")),
            "newer in the new tree",
            "a mirror already in the new tree is untouched"
        )
        try vexpectEqual(
            try VerificationWorkspace.read(current.appendingPathComponent("slot1.md")),
            "owed text",
            "the newer mirror is untouched"
        )
        let archive = current.appendingPathComponent(".legacy-conflicts")
        let archived = try FileManager.default.contentsOfDirectory(at: archive, includingPropertiesForKeys: nil)
        try vexpectEqual(archived.count, 1, "one conflict was archived")
        try vexpectEqual(try VerificationWorkspace.read(archived[0]), "stale", "the old text remains recoverable")
        try vexpect(!FileManager.default.fileExists(atPath: legacyScope.path), "an emptied scope is cleaned up")
    }
}

// MARK: - Command line runner

enum NotesVerification {
    static var isRequested: Bool {
        CommandLine.arguments.contains("--verify")
    }

    final class Tally: @unchecked Sendable {
        var passed = 0
        var failures: [(name: String, detail: String)] = []
    }

    /// Runs every scenario against real folders on disk and exits; used by `make verify`.
    static func runAndExit() -> Never {
        let tally = Tally()
        for testCase in NotesVerificationSuite.cases {
            runOnMainActor {
                do {
                    try await testCase.run()
                    tally.passed += 1
                    print("  ok    \(testCase.name)")
                } catch {
                    tally.failures.append((testCase.name, error.localizedDescription))
                    print("  FAIL  \(testCase.name)\n        \(error)")
                }
            }
        }

        if tally.failures.isEmpty {
            print("all \(tally.passed) checks passed")
            exit(0)
        }
        print("\(tally.failures.count) of \(tally.passed + tally.failures.count) checks failed")
        exit(1)
    }

    /// Awaiting MainActor work needs the main queue drained, and starting the app is not an option
    /// here: pumping the run loop lets the scenario tasks run without a NSApplication.
    private static func runOnMainActor(_ body: @escaping @MainActor () async -> Void) {
        let finished = RunFlag()
        Task { @MainActor in
            await body()
            finished.set()
        }
        while !finished.isSet {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        }
    }
}

final class RunFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}
