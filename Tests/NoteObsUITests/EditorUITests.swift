import AppKit
import SwiftUI

/// SwiftUI can omit its accessibility tree when no assistive client is connected.
/// A non-interactive background supplies the control bounds and enabled state to the test.
struct ControlMarker: NSViewRepresentable {
    let id: String

    final class Marker: NSView {
        var isEnabled = false
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {
        view.identifier = NSUserInterfaceItemIdentifier(id)
        view.isEnabled = context.environment.isEnabled
    }
}

/// A separate executable hosts the real views. All test input is sent to this process.
/// No global hot key, production defaults, folder picker or login item is used.
@main
@MainActor
struct EditorUITests {
    // The hosted macOS desktop is dedicated to this process. On a developer's Mac
    // keep the windows transparent and leave the foreground application alone.
    private static let foreground = ProcessInfo.processInfo.environment["NOTEOBS_UI_FOREGROUND"] == "1"

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(foreground ? .regular : .accessory)
        DispatchQueue.global().asyncAfter(deadline: .now() + 60) {
            print("UI checks exceeded the 60 second deadline")
            exit(1)
        }
        Task {
            do {
                try await run()
                print("all UI checks passed")
                exit(0)
            } catch {
                print("UI check failed: \(error)")
                exit(1)
            }
        }
        app.run()
    }

    private static func wait(_ description: String, until ready: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !ready() {
            if ContinuousClock.now >= deadline { throw VerificationFailure("timeout waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func present(_ window: NSWindow) async throws {
        window.makeKeyAndOrderFront(nil)
        if foreground {
            // A standalone test executable cannot rely on another app yielding focus.
            if !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
            try await wait("active test application") { NSApp.isActive }
            try await wait("key test window") {
                window.isKeyWindow && window.isVisible && window.occlusionState.contains(.visible)
            }
        }
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
    }

    private static func host<Content: View>(_ view: Content, width: CGFloat, height: CGFloat) async throws -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.animationBehavior = .none
        if !foreground { window.alphaValue = 0 }
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(NSSize(width: width, height: height))
        window.center()
        try await present(window)
        return window
    }

    private static func textViews(_ view: NSView) -> [NSTextView] {
        if let text = view as? NSTextView, !text.isFieldEditor { return [text] }
        return view.subviews.flatMap { textViews($0) }
    }

    private static func press(_ id: String, in window: NSWindow) async throws {
        func marker(in view: NSView) -> ControlMarker.Marker? {
            if let marker = view as? ControlMarker.Marker, marker.identifier?.rawValue == id { return marker }
            for child in view.subviews {
                if let result = marker(in: child) { return result }
            }
            return nil
        }
        var target: (NSPoint, NSView)?
        try await wait("enabled control \(id)") {
            guard let root = window.contentView, let frame = root.superview,
                  let view = marker(in: root), view.window === window, view.isEnabled,
                  !view.isHiddenOrHasHiddenAncestor, !view.bounds.isEmpty,
                  root.bounds.contains(view.convert(view.bounds, to: root)) else { return false }
            let point = view.convert(NSPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
            guard let hit = root.hitTest(frame.convert(point, from: nil)),
                  (hit as? NSControl)?.isEnabled != false else { return false }
            // The first layout of a SwiftUI window can precede its hit-test tree.
            // Require the same position and recipient on the next run-loop pass.
            let stable = target?.0 == point && target?.1 === hit
            target = (point, hit)
            return stable
        }
        guard let (point, hit) = target else { throw VerificationFailure("missing control \(id)") }
        print("  click \(id) at \(point), target=\(type(of: hit)), active=\(NSApp.isActive), key=\(window.isKeyWindow)")
        // SwiftUI can render the same button as a native control or inside the
        // hosting view. Only press an accessibility element with the expected ID.
        if let button = hit as? NSButton {
            button.performClick(nil)
            return
        }
        if let element = window.accessibilityHitTest(window.convertPoint(toScreen: point)) as? NSAccessibilityProtocol,
           element.accessibilityIdentifier() == id, element.accessibilityPerformPress() {
            print("  accessibility press \(id)")
            return
        }
        // AppKit buttons wait for mouseUp inside mouseDown. Queue both before dispatch.
        for type in [NSEvent.EventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                timestamp: ProcessInfo.processInfo.systemUptime,
                                                windowNumber: window.windowNumber, context: nil,
                                                eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1,
                                                pressure: type == .leftMouseDown ? 1 : 0) else {
                throw VerificationFailure("could not create mouse event")
            }
            NSApp.postEvent(event, atStart: false)
        }
    }

    private static func key(_ code: UInt16, _ characters: String, in window: NSWindow,
                            modifiers: NSEvent.ModifierFlags = .command, queued: Bool = false) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                                           timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                           characters: characters, charactersIgnoringModifiers: characters,
                                           isARepeat: false, keyCode: code) else {
            throw VerificationFailure("could not create keyboard event")
        }
        if queued {
            NSApp.postEvent(event, atStart: false)
        } else {
            NSApp.sendEvent(event)
        }
    }

    private static func run() async throws {
        let root = try VerificationWorkspace.makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let store = try NotesFileStore(url: folder)
        let initial = "Первая строка"
        let last = "📍 Вторая строка"
        try store.saveSynchronously(text: initial, index: 0)
        try store.saveSynchronously(text: last, index: 6)

        let preferences = InMemorySettingsStore()
        let settings = AppSettings(preferences: preferences)
        settings.setFolderState(.available)
        let model = NotesViewModel(cursorPreferences: preferences, recoveryBase: root.appendingPathComponent("recovery"))
        defer { model.settleRecoveryForTermination(); model.detachFileStore() }
        await model.attachFileStore(store)
        guard let session = model.versionSession else { throw VerificationFailure("failed to attach folder") }
        let panel = try await host(ContentView(viewModel: model, settings: settings, windowState: WindowState()),
                                   width: 440, height: 280)
        let shortcuts = NoteShortcutMonitor()
        shortcuts.isNotesWindow = { $0 === panel }
        shortcuts.start(viewModel: model, settings: settings)
        defer { shortcuts.stop(); panel.close() }
        try await wait("editor") { textViews(panel.contentView!).first?.string == initial }
        guard let editor = textViews(panel.contentView!).first as? NSTextViewCustom else {
            throw VerificationFailure("missing Markdown editor")
        }
        // Window transitions finish asynchronously. A real user can type only after the
        // editor regains focus, including when a comparison window has just closed.
        func focusEditor() async throws {
            try await present(panel)
            panel.makeFirstResponder(editor)
            try await wait("editor focus") { panel.isVisible && panel.firstResponder === editor }
        }
        try await focusEditor()
        let edited = initial + " ✅"
        editor.insertText(" ✅", replacementRange: NSRange(location: initial.utf16.count, length: 0))
        try await wait("typed text") { model.slots[0].text == edited }
        editor.setSelectedRange(NSRange(location: 4, length: 0))
        try await wait("remembered cursor") { model.editorSelection().location == 4 }
        try await press("note.7", in: panel)
        try await wait("seventh note selection") { model.selectedIndex == 6 }
        try await wait("seventh note text") { editor.string == last }
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), edited, "outgoing note saved")
        try key(18, "1", in: panel)
        try await wait("first note and cursor") { editor.string == edited && editor.selectedRange().location == 4 }
        print("  ok    typing, note buttons, keyboard switching and cursor restoration")

        try key(3, "f", in: panel)
        try await wait("search field focus") {
            guard let field = panel.firstResponder as? NSTextView else { return false }
            return field.isFieldEditor && field.window === panel && field.isEditable && field.delegate != nil
        }
        guard let field = panel.firstResponder as? NSTextView else { throw VerificationFailure("missing field") }
        field.insertText("строка", replacementRange: field.selectedRange())
        try await wait("search query") { model.search?.query == "строка" }
        try await wait("two matches") { model.search?.matches.count == 2 }
        try await wait("first match selected") { editor.selectedRange() == (edited as NSString).range(of: "строка") }
        try key(36, "\r", in: panel, modifiers: [])
        let match = (last as NSString).range(of: "строка")
        try await wait("next match") { editor.string == last && editor.selectedRange() == match }
        try key(53, "\u{1B}", in: panel, modifiers: [])
        try await wait("return to editor") { model.search == nil && panel.firstResponder === editor }
        print("  ok    search, Unicode selection and keyboard focus")

        try key(19, "2", in: panel)
        try await wait("empty second note") { editor.string.isEmpty && model.selectedIndex == 1 }
        try await focusEditor()
        let task = "- [x] Сделано ✅"
        editor.insertText(task, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        try key(36, "\r", in: panel, modifiers: [], queued: true)
        let continued = task + "\n- [ ] "
        try await wait("new unchecked item") { editor.string == continued && model.slots[1].text == continued }
        try vexpectEqual(editor.selectedRange(), NSRange(location: continued.utf16.count, length: 0), "caret after marker")
        try key(36, "\r", in: panel, modifiers: [], queued: true)
        try await wait("empty item removed") { editor.string == task + "\n" }
        try await wait("undo available") { editor.undoManager?.canUndo == true && editor.undoManager?.groupingLevel == 0 }
        try vexpect(editor.tryToPerform(NSSelectorFromString("undo:"), with: nil), "editor handles undo")
        try await wait("undo list exit") { editor.string == continued && model.slots[1].text == continued }
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 1)), continued, "list edit persisted")
        try vexpect(editor.tryToPerform(NSSelectorFromString("redo:"), with: nil), "editor handles redo")
        try await wait("redo list exit") { editor.string == task + "\n" && model.slots[1].text == editor.string }
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 1)), task + "\n", "redo persisted")
        editor.setSelectedRange(NSRange(location: task.utf16.count, length: 0))
        try key(36, "\r", in: panel, modifiers: .shift, queued: true)
        try await wait("plain line break") { editor.string == task + "\n\n" }
        print("  ok    list continuation, empty items, undo, redo and Shift-Return")

        try key(18, "1", in: panel)
        try await wait("edited first note") { editor.string == edited }
        func compare(_ expected: Set<String>, button: String) async throws {
            var dismissed = false
            let window = try await host(NoteVersionsView(model: model, index: 0, session: session,
                                                         close: { dismissed = true }), width: 620, height: 340)
            defer { window.close() }
            try await wait("comparison panes") {
                let panes = textViews(window.contentView!)
                return panes.count == 2 && Set(panes.map(\.string)) == expected &&
                    panes.allSatisfy { !$0.isEditable && $0.isSelectable && $0.visibleRect.width > 100 }
            }
            try await press(button, in: window)
            try await wait("comparison dismissed after \(button)") { dismissed }
        }
        try await compare([edited, initial], button: "history.restore")
        try await wait("restored editor") { editor.string == initial }
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), initial, "restored file")
        print("  ok    history comparison and restore button")

        try await focusEditor()
        editor.insertText("local", replacementRange: NSRange(location: 0, length: initial.utf16.count))
        try vexpectEqual(model.slots[0].text, "local", "edit delivered before external change")
        try store.saveSynchronously(text: "external", index: 0)
        await model.flushPendingSaves()
        try vexpectEqual(model.conflicts[0]?.disk, "external", "conflict detected before comparison")
        do {
            try await compare(["local", "external"], button: "conflict.keepFile")
        } catch {
            let versions = try? await model.versions(index: 0, session: session)
            print("  conflict pending=\(model.conflicts[0] != nil), history failure=\(model.historyFailures.contains(0)), draft archived=\(versions?.first?.text == "local")")
            throw error
        }
        try await wait("file chosen") { editor.string == "external" && model.conflicts.isEmpty }
        let versions = try await model.versions(index: 0, session: session)
        try vexpectEqual(versions.first?.text, "local", "draft still recoverable")
        print("  ok    conflict choice updates editor and preserves draft")

        try FileManager.default.removeItem(at: store.fileURL(for: 0))
        try await wait("missing note detected by folder monitor") { model.conflicts[0]?.missing == true }
        try vexpectEqual(editor.string, "external", "missing note stays in the editor")
        try await compare(["external", ""], button: "conflict.keepLocal")
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), "external", "local choice restores file")
        try vexpectEqual(model.saveState(for: 0), .saved, "restored note confirmed")
        print("  ok    external deletion and restore from comparison")

        let url = root.appendingPathComponent("Выбор.zip")
        let archived = "Из архива 📚"
        try await NoteExport(texts: [archived, "skip", "", "", "", "", ""], conflicts: [:]).write(to: url)
        let archive = try await NoteArchive.read(from: url)
        var closed = false
        let review = try await host(ArchiveReviewView(model: model, archive: archive, session: session,
                                                      close: { closed = true }), width: 820, height: 540)
        defer { review.close() }
        try await wait("ZIP preview") {
            Set(textViews(review.contentView!).map(\.string)) == ["external", archived]
        }
        try vexpectEqual(editor.string, "external", "preview does not change the editor")
        try await press("archive.select.1", in: review)
        try await press("archive.restore", in: review)
        try await wait("selective ZIP restore") { closed && editor.string == archived }
        await model.flushPendingSaves()
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 0)), archived, "selected note saved")
        try vexpectEqual(try VerificationWorkspace.read(store.fileURL(for: 6)), last, "unselected note kept")
        print("  ok    ZIP preview and selective restore")
    }
}
