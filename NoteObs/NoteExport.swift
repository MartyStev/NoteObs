import Foundation

/// Capture one editor session before showing the save panel. A later folder switch or
/// another edit must not change which notes are included in this archive.
struct NoteExport: Sendable {
    private let files: [String: String]
    let hasConflicts: Bool

    static func name(_ index: Int, conflict: Bool = false) -> String {
        "slot\(index + 1)" + (conflict ? "-conflict.md" : ".md")
    }

    init(texts: [String], conflicts: [Int: NoteConflict]) {
        var entries: [String: String] = [:]
        for (index, text) in texts.enumerated() {
            entries[Self.name(index)] = text
            if let conflict = conflicts[index] {
                entries[Self.name(index, conflict: true)] = conflict.disk
            }
        }
        files = entries
        hasConflicts = !conflicts.isEmpty
    }

    /// Keep potentially slow compression and destination I/O off the main actor.
    func write(to destination: URL) async throws {
        guard destination.isFileURL, destination.pathExtension.lowercased() == "zip" else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try writeArchive(to: destination) })
            }
        }
    }

    private func writeArchive(to destination: URL) throws {
        let manager = FileManager.default
        let staging = manager.temporaryDirectory.appendingPathComponent("NoteObs-\(UUID().uuidString)")
        try manager.createDirectory(at: staging, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: staging) }
        for (name, text) in files {
            try Data(text.utf8).write(to: staging.appendingPathComponent(name))
        }

        // Only generated slot names go to zip. No source directory enumeration, bookmarks,
        // legacy drafts, archive options from the environment or unrelated Markdown files.
        let zip = Process()
        zip.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        zip.environment = [:]
        zip.currentDirectoryURL = staging
        zip.arguments = ["-q", "-X", "-MM", "notes.zip"] + files.keys.sorted()
        try zip.run()
        zip.waitUntilExit()
        guard zip.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }

        let archive = try Data(contentsOf: staging.appendingPathComponent("notes.zip"), options: .mappedIfSafe)
        try archive.write(to: destination, options: .atomic)
    }
}
