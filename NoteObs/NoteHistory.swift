import Foundation

struct NoteVersion: Identifiable, Sendable {
    let id: String
    let date: Date
    let text: String
}

/// One plain UTF-8 file per revision. Adding a revision never has to rewrite the older ones.
/// The directory lives under the local, canonical recovery scope, outside the Markdown folder.
struct NoteHistory: Sendable {
    struct ArchiveError: Error {}
    static let limit = 30
    private static let queue = DispatchQueue(label: "NoteObs.NoteHistory", qos: .utility)
    private let directory: URL

    init(recovery: RecoveryStore) {
        directory = recovery.directoryURL.appendingPathComponent("history", isDirectory: true)
    }

    private func folder(_ index: Int) -> URL {
        directory.appendingPathComponent("slot\(index + 1)", isDirectory: true)
    }

    private func files(_ index: Int) throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder(index), includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "txt" && timestamp($0) != nil }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private func timestamp(_ url: URL) -> Int64? {
        let name = url.deletingPathExtension().lastPathComponent
        guard name.count == 16, name.allSatisfy(\.isNumber) else { return nil }
        return Int64(name)
    }

    func versions(index: Int) async throws -> [NoteVersion] {
        try await withCheckedThrowingContinuation { continuation in
            Self.queue.async {
                continuation.resume(with: Result {
                    try files(index).prefix(Self.limit).compactMap { url in
                        guard let time = timestamp(url) else { return nil }
                        return NoteVersion(
                            id: url.lastPathComponent,
                            date: Date(timeIntervalSince1970: Double(time) / 1_000_000),
                            text: try String(contentsOf: url, encoding: .utf8)
                        )
                    }
                })
            }
        }
    }

    /// The folder writer waits for the backup before replacing anything on disk.
    func archiveBeforeWrite(_ text: String, index: Int) throws {
        do {
            try Self.queue.sync { try append(text, index: index) }
        } catch {
            throw ArchiveError()
        }
    }

    /// Enqueue in observation order, even when two monitor events arrive back to back.
    func archive(_ text: String, index: Int, includeEmpty: Bool = false,
                 completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        Self.queue.async {
            let saved = (try? append(text, index: index, includeEmpty: includeEmpty)) != nil
            Task { @MainActor in completion(saved) }
        }
    }

    private func append(_ text: String, index: Int, includeEmpty: Bool = false) throws {
        let manager = FileManager.default
        let prior = try files(index)
        if let latest = prior.first {
            if try String(contentsOf: latest, encoding: .utf8).utf8.elementsEqual(text.utf8) { return }
        } else {
            guard includeEmpty || !text.isEmpty else { return }
            try manager.createDirectory(at: folder(index), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        }
        let now = Int64(Date().timeIntervalSince1970 * 1_000_000)
        let time = max(now, (prior.first.flatMap(timestamp) ?? 0) + 1)
        let url = folder(index).appendingPathComponent("\(time).txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        for old in prior.dropFirst(Self.limit - 1) { try manager.removeItem(at: old) }
    }
}
