import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

extension NSApplication {
    /// `activate(ignoringOtherApps:)` is deprecated from macOS 14, where `activate()` replaces it.
    func bringToFront() {
        if #available(macOS 14, *) {
            activate()
        } else {
            activate(ignoringOtherApps: true)
        }
    }
}

extension Notification.Name {
    static let openNoteVersions = Notification.Name("openNoteVersions")
    static let openSettingsWindow = Notification.Name("openSettingsWindow")
}

@MainActor
final class AppContainer {
    static let shared = AppContainer()
    let viewModel = NotesViewModel(cursorPreferences: UserDefaultsStore.standard)
    let settings = AppSettings()
    let windowState = WindowState()

    private var recoveryCancellable: AnyCancellable?
    private let shortcuts = NoteShortcutMonitor()
    private var isShowingFolderAlert = false
    private var isShowingRecoveryAlert = false
    private var isShowingUnreadableAlert = false
    private var hasWarnedAboutStalledFolder = false

    private init() {
        viewModel.fileErrorHandler = { [weak self] in
            self?.handleInvalidFolder()
        }
        viewModel.folderStalledHandler = { [weak self] in
            self?.handleStalledFolder()
        }
        viewModel.folderAnsweredHandler = { [weak self] in
            guard self?.settings.folderState != .opening else { return }
            self?.configureFileStore()
        }
        viewModel.folderUnreadableHandler = { [weak self] slotIndices in
            self?.handleUnreadableSlots(slotIndices)
        }
        settings.folderRetryHandler = { [weak self] picked in
            self?.configureFileStore(picked: picked)
        }

        shortcuts.start(viewModel: viewModel, settings: settings)
        configureFileStore()

        // Text a previous session could not write is the user's call, not ours: ask, never merge
        // it into a note or throw it away silently.
        recoveryCancellable = viewModel.$recoveryOffers
            .sink { [weak self] offers in
                guard !offers.isEmpty else { return }
                self?.presentRecoveryAlert()
            }
    }

    /// Tells the shortcut handler which windows hold the notes; every other window keeps its keys.
    func routeShortcuts(to isNotesWindow: @escaping (NSWindow?) -> Bool) {
        shortcuts.isNotesWindow = isNotesWindow
    }

    private func configureFileStore(picked: URL? = nil) {
        guard settings.hasFolderSelection else {
            viewModel.detachFileStore()
            settings.setFolderState(.unconfigured)
            return
        }
        let selection = settings.folderSelection(picked: picked)
        viewModel.suspendFileStore()
        settings.setFolderState(.opening)
        viewModel.folderSession.open({ try selection.open() }) { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let folder):
                self.settings.didOpen(folder)
                await self.viewModel.attachFileStore(folder.store)
            case .failure:
                self.viewModel.detachFileStore()
                self.settings.setFolderState(.inaccessible)
                self.handleInvalidFolder()
            }
        }
    }

    /// Offers the text the previous session could not write into the folder.
    ///
    /// Resolve competing drafts one slot at a time. Removing the resolved slot publishes the
    /// remaining offers, which brings up the next choice. Single versions still share one alert.
    private func presentRecoveryAlert() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShowingRecoveryAlert else { return }
            let pending = self.viewModel.recoveryOffers
            guard !pending.isEmpty else { return }
            self.isShowingRecoveryAlert = true
            defer { self.isShowingRecoveryAlert = false }

            let alert = NSAlert()
            let grouped = Dictionary(grouping: pending, by: \.index)
            let picker = NSPopUpButton()
            let offers: [RecoveryOffer]
            if let (index, versions) = grouped.filter({ $0.value.count > 1 }).min(by: { $0.key < $1.key }) {
                offers = versions
                alert.messageText = "Заметка \(index + 1) — несколько черновиков"
                alert.informativeText = "Выберите версию для записи в папку. Остальные черновики этой заметки будут удалены. Если оставите файл из папки, удалятся все её черновики."
                alert.accessoryView = Self.draftPicker(versions, picker: picker)
            } else {
                offers = pending
                alert.messageText = "Есть текст, который не записался в папку"
                alert.informativeText = Self.describe(offers)
            }
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Восстановить")
            alert.addButton(withTitle: "Оставить то, что в папке")

            let response = alert.runModal()
            guard offers.allSatisfy(self.viewModel.recoveryOffers.contains) else { return }
            switch response {
            case .alertFirstButtonReturn:
                if picker.numberOfItems > 0 {
                    guard offers.indices.contains(picker.indexOfSelectedItem) else { return }
                    self.viewModel.acceptRecovery(offers[picker.indexOfSelectedItem])
                } else {
                    for offer in offers { self.viewModel.acceptRecovery(offer) }
                }
            case .alertSecondButtonReturn:
                for offer in offers { self.viewModel.declineRecovery(offer) }
            default: break
            }
        }
    }

    private static func draftPicker(_ versions: [RecoveryOffer], picker: NSPopUpButton) -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 210))
        let scroll = NSTextView.scrollableTextView()
        scroll.frame = NSRect(x: 0, y: 36, width: 360, height: 174)
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.string = versions.enumerated().map { offset, version in
                "Вариант \(offset + 1)\n\(version.text.isEmpty ? "(пусто)" : version.text)"
            }.joined(separator: "\n\n")
        }
        picker.frame = NSRect(x: 0, y: 0, width: 360, height: 28)
        picker.addItems(withTitles: versions.indices.map { "Вариант \($0 + 1)" })
        picker.selectItem(at: 0)
        view.addSubview(scroll)
        view.addSubview(picker)
        return view
    }

    private static func describe(_ offers: [RecoveryOffer]) -> String {
        offers.map { offer in
            let preview = offer.text
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            let shortened = preview.count > 60 ? String(preview.prefix(60)) + "…" : preview
            return "Заметка \(offer.index + 1): \(shortened.isEmpty ? "(пусто)" : shortened)"
        }
        .joined(separator: "\n")
    }

    private func handleInvalidFolder() {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isShowingFolderAlert else { return }
            // Suspended, not detached: whatever is typed stays in memory until the folder returns.
            self.viewModel.suspendFileStore()
            self.settings.setFolderState(self.settings.notesFolderPath.isEmpty ? .unconfigured : .inaccessible)
            self.isShowingFolderAlert = true

            let alert = NSAlert()
            alert.messageText = "Папка с заметками недоступна"
            alert.informativeText = "Набранный текст сохранён в памяти. Выберите папку заново, чтобы записать его."
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Выбрать папку")
            alert.addButton(withTitle: "Отмена")
            let response = alert.runModal()
            self.isShowingFolderAlert = false
            if response == .alertFirstButtonReturn {
                self.settings.promptForFolder()
            }
        }
    }

    /// A note file exists but cannot be read. The folder stays closed so the file is never replaced
    /// by a blank note; whatever is typed meanwhile is kept outside the folder.
    private func handleUnreadableSlots(_ slotIndices: [Int]) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            // The state is set even when the alert is already up: it is what keeps the editor closed.
            self.settings.setFolderState(.unreadableNotes)
            guard !self.isShowingUnreadableAlert else { return }
            self.isShowingUnreadableAlert = true

            let names = slotIndices.map { "\($0 + 1)" }.joined(separator: ", ")
            let alert = NSAlert()
            alert.messageText = "Не удалось прочитать заметки в папке"
            alert.informativeText = """
            Заметки: \(names). Их файлы есть в папке, но не читаются: это не текст в UTF-8, \
            либо синхронизация ещё не принесла содержимое.

            Запись в папку остановлена, чтобы не затереть эти файлы. Набранный сейчас текст \
            сохраняется отдельно. Исправьте файлы или дождитесь синхронизации и повторите.
            """
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Повторить")
            alert.addButton(withTitle: "Открыть в Finder")
            alert.addButton(withTitle: "Позже")
            let response = alert.runModal()
            self.isShowingUnreadableAlert = false
            switch response {
            case .alertFirstButtonReturn:
                self.configureFileStore()
            case .alertSecondButtonReturn:
                self.settings.openFolderInFinder()
            default:
                break
            }
        }
    }

    /// The folder is there but silent, which in practice means macOS is still deciding whether this
    /// copy of the app may read it. Re-picking the folder is what answers that question.
    private func handleStalledFolder() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.settings.setFolderState(.awaitingAccess)
            guard !self.hasWarnedAboutStalledFolder else { return }
            self.hasWarnedAboutStalledFolder = true

            let alert = NSAlert()
            alert.messageText = "Нет ответа от папки с заметками"
            alert.informativeText = """
            macOS не подтвердила доступ этой версии приложения к папке, и чтение стоит на месте. \
            Набранный текст сохраняется отдельно, ничего не потеряется.

            Выберите папку ещё раз — это подтверждает доступ — или разрешите его в \
            «Системные настройки → Конфиденциальность и безопасность → Файлы и папки».
            """
            alert.alertStyle = .warning
            alert.addButton(withTitle: "Выбрать папку")
            alert.addButton(withTitle: "Позже")
            let response = alert.runModal()
            if response == .alertFirstButtonReturn {
                self.settings.promptForFolder()
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private let container = AppContainer.shared
    private var window: NSWindow?
    private var windowController: NSWindowController?
    private var versionsWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var settingsWindowController: NSWindowController?
    private var cancellables = Set<AnyCancellable>()
    private var isExporting = false
    private var readingArchive = false
    private var archiveWindow: NSWindow?
    private var isResizingFromWindow = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        
        statusItem = NSStatusBar.system.statusItem(withLength: 22)
        
        if let button = statusItem.button {
            let configuration = NSImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            let image = NSImage(systemSymbolName: "circle", accessibilityDescription: "NoteObs")?
                .withSymbolConfiguration(configuration)
            image?.isTemplate = true
            button.image = image
            button.imagePosition = .imageOnly
            button.imageScaling = .scaleProportionallyDown
            
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.action = #selector(handleStatusItemClick(_:))
            button.target = self
        }

        let contentView = ContentView(
            viewModel: container.viewModel,
            settings: container.settings,
            windowState: container.windowState
        )
        popover.contentSize = NSSize(width: container.settings.windowWidth, height: container.settings.windowHeight)
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: contentView)
        container.routeShortcuts { [weak self] window in
            guard let self, let window else { return false }
            return window === self.window || window === self.popover.contentViewController?.view.window
        }

        container.settings.$quickAccessKey
            .removeDuplicates()
            .sink { [weak self] key in
                guard let self else { return }
                let registered = GlobalShortcut.shared.configure(key) { [weak self] in
                    self?.toggleQuickAccess()
                }
                self.container.settings.quickAccessUnavailable = !registered
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(container.settings.$windowWidth, container.settings.$windowHeight)
            .removeDuplicates { $0 == $1 }
            .sink { [weak self] width, height in
                guard let self else { return }
                self.popover.contentSize = NSSize(width: width, height: height)
                if !self.isResizingFromWindow, let window = self.window, self.container.windowState.isDetached {
                    var frame = window.frame
                    if abs(frame.width - CGFloat(width)) > 1 || abs(frame.height - CGFloat(height)) > 1 {
                        let deltaHeight = CGFloat(height) - frame.height
                        frame.origin.y -= deltaHeight
                        frame.size = CGSize(width: width, height: height)
                        window.setFrame(frame, display: true, animate: false)
                    }
                }
            }
            .store(in: &cancellables)

        container.windowState.$isDetached
            .removeDuplicates()
            .sink { [weak self] detached in
                self?.applyDetach(detached)
            }
            .store(in: &cancellables)

        container.windowState.$isPinned
            .removeDuplicates()
            .sink { [weak self] pinned in
                self?.applyPin(pinned)
            }
            .store(in: &cancellables)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showVersionsWindow),
            name: .openNoteVersions,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(showSettingsWindow),
            name: .openSettingsWindow,
            object: nil
        )

        if !container.settings.hasFolderSelection {
            DispatchQueue.main.async { [weak self] in
                self?.container.settings.promptForFolder()
            }
        }

        container.settings.applyLaunchAtLoginPreferenceOnLaunch()
    }
    
    @objc private func handleStatusItemClick(_ sender: AnyObject?) {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp {
            showContextMenu()
        } else {
            togglePopover(sender)
        }
    }

    private func showContextMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        
        let headerItem = NSMenuItem(title: "Заметки NoteObs", action: nil, keyEquivalent: "")
        headerItem.isEnabled = false
        menu.addItem(headerItem)
        menu.addItem(NSMenuItem.separator())

        for slot in container.viewModel.slots {
            let slotNumber = slot.id + 1
            let trimmed = slot.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = trimmed.isEmpty ? "Пусто" : String(trimmed.prefix(20)).replacingOccurrences(of: "\n", with: " ")
            let title = "\(slotNumber). \(preview)"
            
            let item = NSMenuItem(title: title, action: #selector(selectSlotFromMenu(_:)), keyEquivalent: "")
            item.target = self
            item.tag = slot.id
            if container.viewModel.selectedIndex == slot.id {
                item.state = .on
            }
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        let openFolderItem = NSMenuItem(title: "Открыть папку в Finder", action: #selector(openFolderFromMenu), keyEquivalent: "")
        openFolderItem.target = self
        openFolderItem.isEnabled = container.settings.canOpenFolderInFinder
        menu.addItem(openFolderItem)

        let exportItem = NSMenuItem(title: isExporting ? "Экспортируем заметки…" : "Экспортировать заметки в ZIP…",
                                    action: #selector(exportNotes), keyEquivalent: "")
        exportItem.target = self
        exportItem.isEnabled = !isExporting && container.viewModel.exportSnapshot != nil
        menu.addItem(exportItem)

        let restoreItem = NSMenuItem(title: readingArchive ? "Читаем архив…" : "Восстановить из ZIP…",
                                     action: #selector(openArchive), keyEquivalent: "")
        restoreItem.target = self
        restoreItem.isEnabled = !readingArchive && container.viewModel.versionSession != nil
        menu.addItem(restoreItem)

        let settingsItem = NSMenuItem(title: "Настройки…", action: #selector(showSettingsWindow), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Завершить NoteObs", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func selectSlotFromMenu(_ sender: NSMenuItem) {
        container.viewModel.select(index: sender.tag)
        if container.windowState.isDetached {
            showWindow()
        } else if !popover.isShown {
            togglePopover(nil)
        }
    }

    @objc private func openFolderFromMenu() {
        container.settings.openFolderInFinder()
    }

    @objc private func exportNotes() {
        guard !isExporting, let snapshot = container.viewModel.exportSnapshot else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.zip]
        panel.nameFieldStringValue = "NoteObs.zip"
        panel.prompt = "Экспортировать"
        panel.message = snapshot.hasConflicts
            ? "В архив войдут текущие тексты семи заметок. Версии из папки для нерешённых конфликтов получат суффикс -conflict."
            : "В архив войдут текущие тексты семи заметок, включая несохранённые правки."
        NSApp.bringToFront()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                try await snapshot.write(to: url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                let alert = NSAlert(error: error)
                alert.messageText = "Не удалось экспортировать заметки"
                alert.runModal()
            }
        }
    }

    @objc private func openArchive() {
        let model = container.viewModel
        guard !readingArchive, let session = model.versionSession else { return }
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.zip]
        picker.canChooseDirectories = false
        picker.allowsMultipleSelection = false
        picker.prompt = "Сравнить"
        picker.message = "Выберите архив NoteObs. Перед восстановлением можно сравнить и выбрать заметки."
        NSApp.bringToFront()
        guard picker.runModal() == .OK, let url = picker.url else { return }
        readingArchive = true
        Task {
            defer { readingArchive = false }
            do {
                let archive = try await NoteArchive.read(from: url)
                guard model.versionSession == session else { return }
                archiveWindow?.close()
                let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 930, height: 570),
                                     styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.title = url.lastPathComponent + " — NoteObs"
                panel.subtitle = "Папка назначения — " + container.settings.notesFolderPath
                panel.contentViewController = NSHostingController(rootView: ArchiveReviewView(
                    model: model, archive: archive, session: session, close: { [weak panel] in panel?.close() }
                ))
                panel.delegate = self
                panel.level = container.windowState.isPinned ? .statusBar : .normal
                panel.setContentSize(NSSize(width: 930, height: 570))
                panel.center()
                archiveWindow = panel
                NSApp.bringToFront()
                panel.makeKeyAndOrderFront(nil)
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Не удалось открыть архив"
                alert.informativeText = error.localizedDescription
                alert.runModal()
            }
        }
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    private func toggleQuickAccess() {
        guard NSApp.modalWindow == nil, !NSApp.windows.contains(where: { $0 is NSOpenPanel && $0.isVisible }) else {
            NSApp.bringToFront()
            return
        }
        if container.windowState.isDetached, window?.isKeyWindow == true {
            closeWindow()
            return
        }
        if !container.windowState.isDetached, popover.isShown {
            popover.performClose(nil)
            return
        }
        NSApp.bringToFront()
        togglePopover(nil)
        if container.windowState.isDetached {
            window?.makeKeyAndOrderFront(nil)
        } else {
            popover.contentViewController?.view.window?.makeKey()
        }
    }

    @objc private func togglePopover(_ sender: AnyObject?) {
        if container.windowState.isDetached {
            showWindow()
            return
        }
        guard let button = statusItem.button else { return }
        if popover.isShown {
            popover.performClose(sender)
        } else {
            refreshFromDiskSoon()
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            container.viewModel.requestFocus()
        }
    }

    /// The editor opens with whatever is already in memory; the folder read lands a moment later
    /// instead of holding up the popover.
    private func refreshFromDiskSoon() {
        Task { await container.viewModel.refreshFromDisk() }
    }

    private func applyDetach(_ detached: Bool) {
        if detached {
            if popover.isShown {
                popover.performClose(nil)
            }
            showWindow()
        } else {
            closeWindow()
        }
    }

    private func applyPin(_ pinned: Bool) {
        guard let window else { return }
        window.level = pinned ? .statusBar : .normal
        window.hidesOnDeactivate = false
        if pinned {
            window.collectionBehavior.formUnion([.canJoinAllSpaces, .fullScreenAuxiliary])
            window.orderFrontRegardless()
        } else {
            window.collectionBehavior.remove([.canJoinAllSpaces, .fullScreenAuxiliary])
        }
    }

    private func showWindow() {
        if window == nil {
            let hosting = NSHostingController(
                rootView: ContentView(
                    viewModel: container.viewModel,
                    settings: container.settings,
                    windowState: container.windowState
                )
            )
            hosting.view.wantsLayer = true
            hosting.view.layer?.backgroundColor = NSColor.clear.cgColor
            let width = container.settings.windowWidth
            let height = container.settings.windowHeight
            let newWindow = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            newWindow.titleVisibility = .hidden
            newWindow.titlebarAppearsTransparent = true
            newWindow.isMovableByWindowBackground = true
            newWindow.isReleasedWhenClosed = false
            newWindow.isOpaque = false
            newWindow.backgroundColor = .clear
            newWindow.hasShadow = true
            newWindow.hidesOnDeactivate = false
            newWindow.showsResizeIndicator = true
            newWindow.minSize = NSSize(width: 440, height: 280)

            // Hide standard traffic lights for a clean, seamless floating panel design
            newWindow.standardWindowButton(.closeButton)?.isHidden = true
            newWindow.standardWindowButton(.miniaturizeButton)?.isHidden = true
            newWindow.standardWindowButton(.zoomButton)?.isHidden = true

            newWindow.contentViewController = hosting
            newWindow.center()
            newWindow.delegate = self
            window = newWindow
            windowController = NSWindowController(window: newWindow)
        }
        refreshFromDiskSoon()
        applyPin(container.windowState.isPinned)
        windowController?.showWindow(nil)
        NSApp.bringToFront()
        container.viewModel.requestFocus()
    }

    private func closeWindow() {
        window?.orderOut(nil)
    }

    @objc private func showVersionsWindow() {
        let model = container.viewModel
        guard let session = model.versionSession else { return }
        let index = model.selectedIndex
        versionsWindow?.close()
        let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 490),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.title = "Заметка \(index + 1) — NoteObs"
        panel.contentViewController = NSHostingController(rootView: NoteVersionsView(
            model: model, index: index, session: session, close: { [weak panel] in panel?.close() }
        ))
        panel.delegate = self
        panel.level = container.windowState.isPinned ? .statusBar : .normal
        panel.setContentSize(NSSize(width: 800, height: 490))
        panel.center()
        versionsWindow = panel
        NSApp.bringToFront()
        panel.makeKeyAndOrderFront(nil)
    }

    @objc private func showSettingsWindow() {
        if settingsWindow == nil {
            let hosting = NSHostingController(
                rootView: SettingsView(settings: container.settings)
            )
            let newWindow = NSWindow(
                contentRect: NSRect(origin: .zero, size: hosting.view.fittingSize),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            newWindow.title = "Настройки"
            newWindow.isReleasedWhenClosed = false
            newWindow.contentViewController = hosting
            newWindow.center()
            settingsWindow = newWindow
            settingsWindowController = NSWindowController(window: newWindow)
        }
        settingsWindowController?.showWindow(nil)
        NSApp.bringToFront()
    }

    func windowDidResize(_ notification: Notification) {
        guard let window, notification.object as? NSWindow == window else { return }
        isResizingFromWindow = true
        container.settings.windowWidth = Double(window.frame.width)
        container.settings.windowHeight = Double(window.frame.height)
        isResizingFromWindow = false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        container.viewModel.settleRecoveryForTermination()
        guard container.viewModel.hasMemoryDrafts else { return .terminateNow }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Есть черновики только в памяти"
        alert.informativeText = "Не удалось записать локальные копии. При выходе несохранённый текст может потеряться. Проверьте свободное место и права доступа."
        alert.addButton(withTitle: "Остаться")
        alert.addButton(withTitle: "Выйти")
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobalShortcut.shared.stop()
        // Mirrors land first: the write below is the one that can stall on an unreachable folder,
        // and the text has to be safe before it does.
        container.viewModel.settleRecoveryForTermination()
        container.viewModel.flushPendingSaveSynchronously()
        container.viewModel.settleRecoveryForTermination()
    }

    func windowWillClose(_ notification: Notification) {
        if let archiveWindow, notification.object as? NSWindow === archiveWindow {
            self.archiveWindow = nil
            return
        }
        if let versionsWindow, notification.object as? NSWindow === versionsWindow {
            self.versionsWindow = nil
            return
        }
        if container.windowState.isDetached {
            container.windowState.isDetached = false
        }
    }
}
