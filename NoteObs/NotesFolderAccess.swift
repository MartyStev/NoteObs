import Foundation

/// Keeps a security-scoped folder grant alive for exactly as long as the store that borrowed it.
/// Starting and stopping are paired here so no call site has to remember the balance.
final class SecurityScope: Sendable {
    private let url: URL
    private let granted: Bool

    /// Asks for access when the URL can carry a scope. Plain paths answer "no" and stay untouched.
    init(url: URL, securingAccess: Bool) {
        self.url = url
        self.granted = securingAccess && url.startAccessingSecurityScopedResource()
    }

    var isGranted: Bool { granted }

    deinit {
        if granted {
            url.stopAccessingSecurityScopedResource()
        }
    }
}

/// The slice of settings storage the app reads and writes. UserDefaults in the app, a dictionary in
/// the checks, so a regression run never leaves files behind in the user's preferences.
protocol SettingsStore {
    func object(forKey key: String) -> Any?
    func string(forKey key: String) -> String?
    func data(forKey key: String) -> Data?
    func set(_ value: Any?, forKey key: String)
}

struct UserDefaultsStore: SettingsStore {
    /// Computed rather than stored: UserDefaults is thread-safe, so there is no shared state to guard.
    static var standard: UserDefaultsStore { UserDefaultsStore(UserDefaults.standard) }

    /// Another preferences domain, used to read what an earlier build saved under a different name.
    init(domain: String) {
        defaults = UserDefaults(suiteName: domain) ?? .standard
    }

    private let defaults: UserDefaults

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    func object(forKey key: String) -> Any? {
        defaults.object(forKey: key)
    }

    func string(forKey key: String) -> String? {
        defaults.string(forKey: key)
    }

    func data(forKey key: String) -> Data? {
        defaults.data(forKey: key)
    }

    func set(_ value: Any?, forKey key: String) {
        defaults.set(value, forKey: key)
    }
}

/// One folder, possibly several spellings of its path. A bookmark hands back `/private/var/...`
/// where a stored path says `/var/...`, and the two strings have to be known as the same folder:
/// the app decides "this is the folder we were suspended on" and files the unwritten-text mirrors
/// by this key, so an unresolved spelling would hide a folder's own recovery from itself.
struct NotesFolderIdentity: Sendable {
    let raw: String
    let canonical: String

    init(path: String) {
        raw = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL.path
        canonical = FileManager.default.fileExists(atPath: raw)
            ? (raw as NSString).resolvingSymlinksInPath : raw
    }

    static func key(for path: String) -> String {
        NotesFolderIdentity(path: path).canonical
    }
}

/// Where the notes folder lives, and how the app gets back into it after a relaunch.
/// The stored bookmark outranks the plain path because the bookmark is what can carry an access
/// grant; the path is the fallback for setups saved before bookmarks existed.
enum NotesFolderResolver {
    static func folderURL(store: SettingsStore, pathKey: String, bookmarkKey: String) -> URL? {
        let selection = FolderSelection(path: store.string(forKey: pathKey) ?? "", bookmark: store.data(forKey: bookmarkKey))
        guard let resolved = selection.resolve() else { return nil }
        if let updated = resolved.updatedBookmark { store.set(updated, forKey: bookmarkKey) }
        return resolved.url
    }

    /// Remembers a folder the user picked. The security-scoped form is preferred; a plain bookmark
    /// is stored when the system refuses to grant a scope, which is normal outside a sandbox.
    static func storeBookmark(
        for url: URL,
        store: SettingsStore,
        pathKey: String,
        bookmarkKey: String
    ) {
        store.set(bookmarkData(for: url), forKey: bookmarkKey)
        store.set(url.path, forKey: pathKey)
    }

    static func bookmarkData(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(
            options: .withSecurityScope,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return scoped
        }
        return try? url.bookmarkData()
    }
}

/// Snapshot the selected folder on the main actor. Resolving a bookmark, requesting a grant and
/// probing a cloud folder can all block. The worker must never write an old choice to preferences.
struct FolderSelection: Sendable {
    let path: String
    let bookmark: Data?
    var picked: URL?

    func resolve() -> (url: URL, updatedBookmark: Data?)? {
        if let picked {
            return (picked, NotesFolderResolver.bookmarkData(for: picked))
        }
        var stale = false
        if let bookmark,
           let url = try? URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale),
           FileManager.default.fileExists(atPath: url.path) {
            return (url, stale ? NotesFolderResolver.bookmarkData(for: url) : nil)
        }
        guard !path.isEmpty else { return nil }
        return (URL(fileURLWithPath: path, isDirectory: true), nil)
    }

    func open() throws -> OpenedFolder {
        guard let resolved = resolve() else { throw NotesFileStoreError.folderMissing }
        let store = try NotesFileStore(url: resolved.url, securingAccess: true)
        return OpenedFolder(store: store, updatedBookmark: resolved.updatedBookmark)
    }
}

struct OpenedFolder: Sendable {
    let store: NotesFileStore
    let updatedBookmark: Data?
}
