<p align="center">
  <img src="docs/icon.png" width="128" alt="NoteObs icon: the Big Dipper drawn as seven colored stars">
</p>

<h1 align="center">NoteObs</h1>

<p align="center">
  Seven quick notes in the macOS menu bar.<br>
  Each one is a plain Markdown file in any folder you choose, including a cloud drive.
</p>

<p align="center">
  macOS 13+ · Swift 6.2 · no accounts, no servers · free · MIT license
</p>

<p align="center">
  <img src="docs/screenshots/panel.png" height="260" alt="The NoteObs panel open from the menu bar, showing a note with checkboxes and a link">
  &nbsp;
  <img src="docs/screenshots/window.png" height="260" alt="The same note detached into a floating window">
</p>

---

## The idea: any folder, synced by the cloud you already use

NoteObs has no server, no cloud and no account of its own. Your notes are the files `slot1.md … slot7.md` in the folder you pick, and nothing else.

- **Want sync between Macs?** Pick a folder inside a cloud drive that is already installed: iCloud Drive, OneDrive, Dropbox, Google Drive, Yandex Disk and so on. The drive's own client does the syncing, and there is nothing to sign in to in NoteObs.
- **Don't need sync?** Any local folder works.
- **Switching clouds?** Just pick another folder.
- The notes stay your files: open them in any editor, in Finder, in Obsidian or anything else. `obsidian://` links in the text are clickable, but Obsidian itself is not required.

## Features

- Seven notes, each with its own color. The menu bar icon opens a panel, which can also be detached into a window and pinned above other windows.
- Press `⌃⌥N` from any app to show or hide NoteObs. Choose another preset or turn the shortcut off in Settings → Система. If another app already uses the shortcut, NoteObs shows a warning there.
- Click the magnifying glass or press `⌘F` to search all seven notes, including unsaved edits. Search ignores case, starts at the current note and wraps around. The counter shows your position among all matches.
- Each note remembers its insertion point across switches and restarts. Only cursor offsets are saved in local preferences, grouped by folder.
- Click the clock beside search to compare the current note with a previous version. Pick a timestamp and click **Восстановить** to restore it. The replaced text goes into history too.
- When unsaved edits conflict with the file, click **Сравнить** to review both texts side by side. Keep your draft, keep the file or decide later. You can copy text between the preview and the editor to combine edits manually.
- Markdown text with clickable links (`https://`, `mailto:`, `obsidian://`) and checkboxes (`- [ ]` / `- [x]`).
- Font family and size, panel color and opacity, blur style, window size, launch at login.
- Right-click the icon for the list of notes, "Open folder in Finder", "Settings…" and "Quit NoteObs".

The interface language is Russian.

### Keyboard shortcuts

| Shortcut | Action |
|---|---|
| `⌃⌥N` | Show or hide NoteObs from any app (default) |
| `⌘F` | Search all seven notes |
| `Return` / `⇧Return` or `⌘G` / `⇧⌘G` | Next / previous match while searching |
| `Esc` | Close search and return to the editor at the match |
| `⌘1` … `⌘7` | Jump to note 1–7 |
| `⌘⌥←` / `⌘⌥→` | Previous / next note |
| `⌘⇧C` | Toggle the checkbox on the current line (works on any keyboard layout) |
| `⌘←` / `⌘→` | Start / end of line, as in any editor |

Only the show/hide shortcut is global. The other shortcuts work inside the NoteObs panel and window.

## How notes are stored, and why they don't get lost

A cloud folder behaves differently from a local disk: access may wait for a macOS permission prompt, a file may not be downloaded yet, the provider may stall on a write, and a newer version may arrive from another Mac. NoteObs is built for exactly that:

- **Unsaved text has a local backup.** Changes are queued in `~/Library/Application Support/NoteObs/recovery`, outside the cloud folder. Rapid edits to the same draft share a pending write that keeps the latest text. If the app quits before the folder took the text, NoteObs offers to restore it on the next launch.
- **Nothing is written over an existing note until the folder has loaded.** Text typed while a note is loading stays in a separate draft. If more than one draft survived, you can review the versions and choose one to restore or keep the folder copy. This decision discards the other drafts for that note.
- **Conflicts pause one note.** On each save, including retries and quit, NoteObs checks the file against the last known text. A different edit pauses writes for that note while the draft continues to update locally. Choosing a version checks the file again. If you quit before deciding, the draft appears as a recovery offer on the next launch.
- **History stays on this Mac.** NoteObs keeps up to 30 previous versions per note and folder as plain UTF-8 files in `~/Library/Application Support/NoteObs/recovery/<folder scope>/history/`. Copies can outlive a deleted note or a folder switch. A save waits for the previous text to be archived. A clean note also archives its previous text when NoteObs observes an external change. A warning appears if local archiving fails.
- **An unreadable file never turns into an empty note.** If a file exists but can't be read (not UTF-8, not downloaded yet), writing to the folder stops, and NoteObs offers to open the folder in Finder and check again.
- **A slow or stalled folder doesn't freeze the app.** A read waits up to 5 seconds; if macOS is still asking for access, NoteObs says so and reconnects the folder on its own once it answers. A write that is taking too long is flagged as "not saving".
- **Failed writes are retried** with a growing delay, and each note has its own queue, so working in one note never cancels another's write.

### Limitations

- History covers saves and changes observed while NoteObs is open. It cannot reconstruct intermediate edits made elsewhere.
- Another editor can still write between the final check and atomic replacement. Cloud clients can also create their own conflict copies. NoteObs only compares the seven slot files it sees locally.
- The first time you pick a folder in a cloud drive, macOS asks for permission to access its files, and you need to approve it.

## Installation

After `make release-app`, the build is in `dist/` (not tracked in git): `NoteObs.app`, `NoteObs.dmg` and a zip archive. Drag `NoteObs.app` into Applications.

The build is ad-hoc signed (no Developer ID), so on another Mac macOS will warn about an unidentified developer on first launch: right-click the app and choose "Open".

## Building from source

Requires macOS 13+ and Swift 6.2 (Command Line Tools are enough; Xcode is optional).

```bash
make verify        # build and run the verification scenarios against real folders
make release-app   # release build, checks, NoteObs.app + dmg + zip in dist/
make icon          # redraw the icon, Assets/AppIcon.icns
```

`make verify` is the regression gate: the scenarios in `NoteObs/Verification.swift` run against temporary folders and never touch your notes or settings. They live inside the app itself (`NoteObs --verify`) because a Command Line Tools installation has no XCTest, so `swift test` would build fine and run zero tests.

## Project layout

| File | Responsibility |
|---|---|
| `NotesViewModel.swift` | Editor state, reconciling notes with the folder and recovery choices |
| `FolderSession.swift` | Background folder checks, read ordering, timeouts and late answers |
| `SaveCoordinator.swift` | Per-note delayed writes, retries, stall indicators and flushing before exit |
| `NotesFileStore.swift` | Reading and writing `slotN.md`, the per-folder write queue, protection for unreadable files |
| `NoteHistory.swift`, `NoteVersionsView.swift` | Bounded local version history, comparison and conflict choices |
| `RecoveryStore.swift` | Backups of unconfirmed text, and carrying them over from earlier builds |
| `NotesExternalChangeMonitor.swift` | Watching the files for outside changes |
| `NotesFolderAccess.swift` | Folder bookmarks and access, one identity for a folder reached by different paths |
| `AppDelegate.swift` | Menu bar icon, panel and window, dialogs about the folder's state |
| `AppSettings.swift`, `SettingsMigration.swift` | Settings, and carrying them over from earlier bundle identifiers |
| `Views.swift`, `MarkdownStyling.swift`, `Checklist.swift` | UI, link styling, checkboxes |
| `NoteShortcuts.swift` | Keyboard shortcuts |
| `GlobalShortcut.swift` | System-wide hot key registration and cleanup |
| `NoteNavigation.swift` | Background search and per-folder cursor positions |
| `Verification.swift` | The verification scenarios (`make verify`) |
| `Tests/NoteObsTests` | A thin wrapper that shows the same scenarios in Xcode's test navigator |
| `Tools/make-icon.swift` | The icon: the Big Dipper, one star per note, each in its note's color |

Repository structure:

```
NoteObs/            app sources (Swift, Info.plist)
Tests/              scenario wrapper for Xcode
Tools/              icon drawing script
Assets/             the finished AppIcon.icns
docs/               images for this README (icon, screenshots)
Package.swift       SwiftPM build (swift build / make)
NoteObs.xcodeproj   Xcode project (same sources)
Makefile            verify, release-app, icon
CHANGELOG.md        what changed in each version
LICENSE             MIT license
```

## License

[MIT](LICENSE) © 2026 MartyStev. Free to use, modify and distribute, as long as the copyright notice is kept.
