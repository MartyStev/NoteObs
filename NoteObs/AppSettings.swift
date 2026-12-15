import AppKit
import Combine
import SwiftUI

enum NotesFolderState {
    case unconfigured
    case opening
    case available
    case inaccessible
    /// The folder is known and selected, but macOS has not answered a single read from it: the
    /// system is holding the request for a consent decision the app is never told about.
    case awaitingAccess
    /// The folder opens, but some note files in it will not read. Nothing is written into it until
    /// they do, and the user needs the folder itself to repair them.
    case unreadableNotes
}

enum AppFontFamily: String, CaseIterable, Identifiable {
    case monospaced = "monospaced"
    case system = "system"
    case serif = "serif"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .monospaced: return "Моноширинный"
        case .system: return "Системный"
        case .serif: return "С засечками"
        }
    }

    func nsFont(size: CGFloat) -> NSFont {
        switch self {
        case .monospaced:
            return NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        case .system:
            return NSFont.systemFont(ofSize: size, weight: .regular)
        case .serif:
            if let serifFont = NSFont(name: "Georgia", size: size) {
                return serifFont
            }
            return NSFont.systemFont(ofSize: size, weight: .regular)
        }
    }
}

enum BlurMaterial: String, CaseIterable, Identifiable {
    case hud = "hud"
    case underWindow = "underWindow"
    case popover = "popover"
    case menu = "menu"
    case sidebar = "sidebar"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .hud: return "Тёмное стекло (HUD)"
        case .underWindow: return "Системное (Under Window)"
        case .popover: return "Всплывающее (Popover)"
        case .menu: return "Меню (Menu)"
        case .sidebar: return "Боковая панель (Sidebar)"
        }
    }

    var nsMaterial: NSVisualEffectView.Material {
        switch self {
        case .hud: return .hudWindow
        case .underWindow: return .underWindowBackground
        case .popover: return .popover
        case .menu: return .menu
        case .sidebar: return .sidebar
        }
    }
}

@MainActor
final class AppSettings: ObservableObject {
    private let preferences: SettingsStore

    @Published var notesFolderPath: String {
        didSet {
            preferences.set(notesFolderPath, forKey: Self.userDefaultsKey)
        }
    }

    @Published private(set) var folderState: NotesFolderState

    @Published var themeColor: NSColor {
        didSet {
            preferences.set(Self.encodeColor(themeColor), forKey: Self.themeColorKey)
        }
    }

    @Published var fontSize: Double {
        didSet {
            preferences.set(fontSize, forKey: Self.fontSizeKey)
        }
    }

    @Published var fontFamily: AppFontFamily {
        didSet {
            preferences.set(fontFamily.rawValue, forKey: Self.fontFamilyKey)
        }
    }

    @Published var backgroundOpacity: Double {
        didSet {
            preferences.set(backgroundOpacity, forKey: Self.backgroundOpacityKey)
        }
    }

    @Published var blurMaterial: BlurMaterial {
        didSet {
            preferences.set(blurMaterial.rawValue, forKey: Self.blurMaterialKey)
        }
    }

    @Published var windowWidth: Double {
        didSet {
            preferences.set(windowWidth, forKey: Self.windowWidthKey)
        }
    }

    @Published var windowHeight: Double {
        didSet {
            preferences.set(windowHeight, forKey: Self.windowHeightKey)
        }
    }

    @Published var quickAccessKey: QuickAccessKey {
        didSet { preferences.set(quickAccessKey.rawValue, forKey: Self.quickAccessKeyName) }
    }
    @Published var quickAccessUnavailable = false

    @Published var launchAtLoginEnabled: Bool {
        didSet {
            guard !isInternalLaunchAtLoginUpdate else { return }
            let desired = launchAtLoginEnabled
            let previous = oldValue

            preferences.set(desired, forKey: Self.launchAtLoginKey)

            launchAtLoginApplyTask?.cancel()
            launchAtLoginApplyTask = Task { @MainActor in
                do {
                    try LaunchAtLoginManager.setEnabled(desired)
                } catch {
                    await presentLaunchAtLoginError(error)
                    isInternalLaunchAtLoginUpdate = true
                    launchAtLoginEnabled = previous
                    preferences.set(previous, forKey: Self.launchAtLoginKey)
                    isInternalLaunchAtLoginUpdate = false
                }
            }
        }
    }

    static let userDefaultsKey = "notesFolderPath"
    static let bookmarkKey = "notesFolderBookmark"
    static let themeColorKey = "themeColorRGBA"
    static let quickAccessKeyName = "quickAccessKey"
    static let launchAtLoginKey = "launchAtLoginEnabled"
    static let fontSizeKey = "editorFontSize"
    static let fontFamilyKey = "editorFontFamily"
    static let backgroundOpacityKey = "backgroundOpacity"
    static let blurMaterialKey = "blurMaterial"
    static let windowWidthKey = "windowWidth"
    static let windowHeightKey = "windowHeight"

    /// Everything the app saves about itself, as opposed to the AppKit window positions it also owns.
    static let persistedKeys = [
        userDefaultsKey, bookmarkKey, themeColorKey, quickAccessKeyName, launchAtLoginKey, fontSizeKey, fontFamilyKey,
        backgroundOpacityKey, blurMaterialKey, windowWidthKey, windowHeightKey
    ]

    private var isInternalLaunchAtLoginUpdate = false
    private var launchAtLoginApplyTask: Task<Void, Never>?

    convenience init() {
        // Before any read below: a renamed bundle id starts with an empty preferences domain.
        let preferences = UserDefaultsStore.standard
        SettingsIdentityMigration.migrate(keys: Self.persistedKeys, to: preferences)
        self.init(preferences: preferences)
    }

    init(preferences: SettingsStore) {
        self.preferences = preferences

        let path = preferences.string(forKey: Self.userDefaultsKey) ?? ""
        notesFolderPath = path
        folderState = path.isEmpty && preferences.data(forKey: Self.bookmarkKey) == nil ? .unconfigured : .opening

        if let stored = preferences.object(forKey: Self.themeColorKey) as? [Double],
           let color = Self.decodeColor(stored) {
            themeColor = color
        } else {
            themeColor = NSColor(calibratedRed: 0.17, green: 0.16, blue: 0.09, alpha: 1.0)
        }

        let storedSize = (preferences.object(forKey: Self.fontSizeKey) as? NSNumber)?.doubleValue ?? 0
        fontSize = storedSize >= 10 ? storedSize : 14.0

        if let rawFamily = preferences.string(forKey: Self.fontFamilyKey),
           let family = AppFontFamily(rawValue: rawFamily) {
            fontFamily = family
        } else {
            fontFamily = .monospaced
        }

        if let op = (preferences.object(forKey: Self.backgroundOpacityKey) as? NSNumber)?.doubleValue {
            backgroundOpacity = min(1.0, max(0.0, op))
        } else {
            backgroundOpacity = 0.35
        }

        if let rawBlur = preferences.string(forKey: Self.blurMaterialKey),
           let material = BlurMaterial(rawValue: rawBlur) {
            blurMaterial = material
        } else {
            blurMaterial = .popover
        }

        let storedWidth = (preferences.object(forKey: Self.windowWidthKey) as? NSNumber)?.doubleValue ?? 0
        windowWidth = storedWidth >= 400 ? storedWidth : 720.0

        let storedHeight = (preferences.object(forKey: Self.windowHeightKey) as? NSNumber)?.doubleValue ?? 0
        windowHeight = storedHeight >= 260 ? storedHeight : 420.0

        quickAccessKey = preferences.string(forKey: Self.quickAccessKeyName)
            .flatMap(QuickAccessKey.init(rawValue:)) ?? .controlOptionN
        launchAtLoginEnabled = preferences.object(forKey: Self.launchAtLoginKey) as? Bool ?? false
    }

    var hasFolderSelection: Bool {
        !notesFolderPath.isEmpty || preferences.data(forKey: Self.bookmarkKey) != nil
    }

    var isFolderReady: Bool {
        folderState == .available
    }

    /// Showing the folder in Finder is how the user repairs unreadable notes, so it stays available
    /// while the app refuses to write there.
    var canOpenFolderInFinder: Bool {
        folderState == .available || folderState == .unreadableNotes
    }

    /// Notes stay writable while access is pending: the text goes to the mirror outside the folder,
    /// so a permission stall cannot lock the user out of the note they came to write.
    var isEditorUsable: Bool {
        folderState == .available || folderState == .awaitingAccess
    }

    /// Set by the app container: re-runs the folder opening, for after access has been granted
    /// in System Settings.
    var folderRetryHandler: ((URL?) -> Void)?

    func retryFolderAccess() {
        folderRetryHandler?(nil)
    }

    func promptForFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        // Any folder works; one inside a cloud drive is how notes reach the user's other Macs, with
        // that drive's own client doing the sync and no account in this app.
        panel.message = "Выберите папку с заметками. Папка в iCloud Drive, OneDrive, Dropbox или другом облаке синхронизирует заметки между вашими Mac."
        if !notesFolderPath.isEmpty {
            // Re-picking the folder it already points at is the one click that restores access.
            panel.directoryURL = URL(fileURLWithPath: notesFolderPath, isDirectory: true)
        }
        // A menu bar app has no windows of its own; without this the panel can open behind others.
        NSApp.bringToFront()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }

            guard let self else { return }
            // Persist the choice immediately, before the system has answered the bookmark request.
            self.preferences.set(nil, forKey: Self.bookmarkKey)
            self.notesFolderPath = url.path
            self.folderRetryHandler?(url)
        }
    }

    func folderSelection(picked: URL?) -> FolderSelection {
        FolderSelection(path: notesFolderPath, bookmark: preferences.data(forKey: Self.bookmarkKey), picked: picked)
    }

    func didOpen(_ folder: OpenedFolder) {
        if let data = folder.updatedBookmark {
            preferences.set(data, forKey: Self.bookmarkKey)
        }
        notesFolderPath = folder.store.folderURL.path
        folderState = .available
    }

    func openFolderInFinder() {
        guard canOpenFolderInFinder else { return }
        let url = URL(fileURLWithPath: notesFolderPath, isDirectory: true)
        NSWorkspace.shared.open(url)
    }

    func setThemeColor(from color: Color) {
        themeColor = NSColor(color)
    }

    func setFolderState(_ state: NotesFolderState) {
        folderState = state
    }

    func applyLaunchAtLoginPreferenceOnLaunch() {
        let desired = launchAtLoginEnabled
        Task { @MainActor in
            do {
                try LaunchAtLoginManager.setEnabled(desired)
            } catch {
                await presentLaunchAtLoginError(error)
                isInternalLaunchAtLoginUpdate = true
                launchAtLoginEnabled = LaunchAtLoginManager.isEnabled
                preferences.set(launchAtLoginEnabled, forKey: Self.launchAtLoginKey)
                isInternalLaunchAtLoginUpdate = false
            }
        }
    }

    private static func encodeColor(_ color: NSColor) -> [Double] {
        let rgb = color.usingColorSpace(.deviceRGB) ?? color
        return [Double(rgb.redComponent), Double(rgb.greenComponent), Double(rgb.blueComponent), Double(rgb.alphaComponent)]
    }

    private static func decodeColor(_ components: [Double]) -> NSColor? {
        guard components.count == 4 else { return nil }
        return NSColor(
            calibratedRed: CGFloat(components[0]),
            green: CGFloat(components[1]),
            blue: CGFloat(components[2]),
            alpha: CGFloat(components[3])
        )
    }

    private func presentLaunchAtLoginError(_ error: Error) async {
        let alert = NSAlert()
        alert.messageText = "Не удалось настроить автозапуск"
        alert.informativeText = "macOS отклонила запрос на добавление приложения в автозапуск.\n\n\(error.localizedDescription)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

