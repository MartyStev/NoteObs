# Changelog

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions match `CFBundleShortVersionString`.

## [1.2.1] — 2026-12-30

### Fixed
- Keep the latest draft in memory when the local recovery directory cannot be written. Show a warning and ask before quitting while a draft has no backup.
- Stop reads and writes when a folder link changes target or a different directory replaces the opened folder.
- Offer a comparison for external deletion or clearing of a note. Keep the previous text in history and offer unresolved drafts on restart.
- Reconcile folder changes after the file watchers start, including edits made during initial loading.
- Skip superseded writes waiting in the folder queue so intermediate drafts do not fill version history.

### Tests
- Added nine regression scenarios and a UI check that restores a deleted file through the comparison window.

## [1.2] — 2026-12-15

### Added
- Restore selected notes from a NoteObs ZIP backup. Compare current and incoming texts, choose a conflict copy if available and select nonempty changes in one click.
- The preview checks the entire selection before editing. Restored notes use the same local history, recovery and conflict handling as other edits.
- The ZIP reader checks file names, regular file types, sizes, checksums and UTF-8. Both the compressed archive and total expanded contents are limited to 64 MiB.
- Nine regression checks and a native UI scenario cover ZIP reading, selective restore, damaged archives and concurrent edits.

### Changed
- The UI tests no longer explicitly bring their transparent windows to the foreground.

### Fixed
- Folder reads use a monotonic deadline. A delayed timer can no longer make an overdue snapshot appear current.

## [1.1] — 2026-12-15

### Added
- Return continues Markdown bullet lists, numbered items and checklists at the end of a line. An empty item exits the list. Shift-Return keeps the regular line break.
- Save indicators next to the seven note selectors identify pending writes, retries, paused access, recovery and conflicts. The status is also available in tooltips and to VoiceOver.
- The menu bar context menu exports all seven notes to a ZIP file. The snapshot includes unsaved edits and an extra file for each unresolved conflict.
- Six regression scenarios cover lists, per-note save status and archive contents. A native editor scenario checks checklist editing, Undo, Redo and Shift-Return.

### Fixed
- Undo and Redo synchronize the editor and saved file when AppKit changes text storage without delivering its usual editing notification.

## [1.0] — 2026-12-15

### Added
- Four native UI scenarios exercise the editor, keyboard navigation, search, version restoration and conflict decisions. A regression check covers preference persistence without touching the user's settings.
- GitHub Actions runs the regression and UI suites on pull requests and pushes to main. Version tags and manual runs also produce distribution artifacts.
- The release script supports Developer ID signing and optional notarization with a local Keychain profile.

### Changed
- One universal build runs on Apple silicon and Intel. The signed bundle includes the license, the DMG includes an Applications shortcut, and both archives ship with SHA-256 checksums.
- Distribution files are staged until the release binary, code signature and archives pass verification.

## [0.9] — 2026-12-15

### Added
- Local version history keeps up to 30 previous texts for each note in each folder. The clock button opens a side-by-side comparison with an option to restore a version.
- When a file and an unsaved draft diverge, NoteObs pauses that note and lets you keep either version or decide later. Further typing stays in the recovery draft.
- Ten regression checks cover version retention, restoration, conflicting edits, reconnects, retries, queued writes, local backup failure and quitting.

### Changed
- Saving rechecks the file before replacement, including retries and the final flush at quit. A file that changes again during review requires a new decision.
- Restoring a version and resolving a conflict preserve the replaced text in local history.

## [0.8] — 2026-12-15

### Added
- A global shortcut shows or hides the panel or detached window. The default is `⌃⌥N`. Settings offers two alternatives and an off switch.
- Search all seven notes with `⌘F`, including pending edits. Use Return and Shift+Return to move between matches or Escape to resume editing.
- NoteObs remembers the cursor in each note across switches and restarts, separately for each folder.
- Eight regression checks cover search, keyboard shortcuts, cursor persistence and folder isolation.

## [0.7] — 2026-12-15

### Fixed
- A late refresh can no longer roll back a newer result or disconnect a folder that already answered.
- Opening a folder through a symbolic link and opening its target now find the same recovery drafts, including drafts created through a differently named link in 0.6.1.
- When a legacy draft conflicts with a file of the same name, the old copy is kept in `.legacy-conflicts` and stays out of future recovery prompts.
- Settings migration keeps each folder path and its bookmark together. An older bookmark cannot override a newer path.

### Changed
- Bookmark resolution and folder checks run off the main thread. You can pick another folder while waiting for a slow one.
- Folder reads and per-note saves now have separate coordinators. Write timers start when a write actually begins.
- The editor uses TextKit's edit ranges to update link styling. Local recovery combines queued edits to the same draft.
- Eight new regression checks cover ordering, folder selection, recovery, migration and editing large Unicode notes.

## [0.6.1] — 2026-12-15

### Fixed
- Saving and quitting now preserve a note when the app loses permission to read it.
- Typing while the app creates missing slot files stays in local recovery until the editor has loaded the folder. Declining recovery can no longer leave a queued write behind.
- Switching away from a folder that never finished loading keeps its draft out of the next folder.
- Early typing gets its own recovery file. When several drafts of a note survive, the recovery dialog lets you read them and choose one. Existing 0.6 drafts remain readable.
- The verification runner no longer cleans up directories in the user's recovery folder.

### Added
- Six regression checks covering denied reads, interrupted loading, folder changes and recovery decisions.

## [0.6] — 2026-10-16

### Added
- App icon: the Big Dipper, seven stars for the seven notes, each in its note's color (`make icon`).
- An "unreadable notes" state: a dialog and a screen with "Check again" and "Open in Finder" buttons.
- A folder that answers late (for example after macOS grants access) is reopened automatically.
- The "not saving" hint now also appears for a write that the cloud folder holds for more than 5 seconds.
- A hint about cloud drives in the folder picker, VoiceOver labels, and a `README.md`.
- `make release-app` builds `dist/NoteObs.app`, a dmg and a zip, signed ad hoc.

### Changed
- New bundle identifier `dev.martystev.noteobs`. Settings and unsent recovery backups from earlier builds are carried over automatically.
- Notes are walked with `⌘⌥←/→`; `⌘←/→` move the caret within the line again. `⌘1…7` and the arrows only act in the notes window.
- A checkbox toggles when you click the `[ ]` itself; links open on a single click; `⌘⇧C` works on non-Latin keyboard layouts.
- Writes go through a separate queue per folder, and each note has its own retry queue.
- Consistent wording across the interface.

### Fixed
- Notes from one folder no longer end up in another when the read of the newly chosen folder stalls.
- A file that exists but can't be read is no longer turned into an empty note or overwritten.
- Text typed before the folder was loaded no longer overwrites notes that haven't been read yet: it is offered back for restoring.
- Picking the same folder again no longer overwrites a note that was updated on another Mac.
- Typing in one note no longer hides an outside edit to another.
- A note emptied while the folder was away stays empty when the folder reconnects.
- The folder is no longer opened twice at launch; picking the same folder again reopens it.
- Quitting no longer waits more than 2 seconds on a stalled write.
- The undo stack is cleared when the note changes; font and colors are no longer reapplied on every keystroke.

## [0.5]

First version with the current feature set: seven notes in the menu bar, storage in `slotN.md`, and backups of unsaved text.
