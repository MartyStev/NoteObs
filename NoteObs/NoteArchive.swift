import Foundation

/// A snapshot exported by NoteObs. Archive paths are never used as filesystem paths.
struct NoteArchive: Sendable {
    struct Entry: Identifiable, Sendable {
        let id: Int
        let text: String
        let conflict: String?
    }

    enum ReadError: LocalizedError {
        case invalid, tooLarge, unreadableText(String)

        var errorDescription: String? {
            switch self {
            case .invalid:
                return "Выберите целый ZIP-архив NoteObs с файлами slot1.md — slot7.md без пароля и вложенных папок."
            case .tooLarge:
                return "Размер ZIP и общий размер распакованных заметок не должны превышать 64 МиБ."
            case .unreadableText(let name):
                return "Не удалось прочитать \(name) как текст UTF-8."
            }
        }
    }

    let entries: [Entry]
    private static let limit = 64 * 1024 * 1024

    static func read(from url: URL) async throws -> NoteArchive {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try load(url) })
            }
        }
    }

    private static func load(_ url: URL) throws -> NoteArchive {
        guard url.isFileURL, url.pathExtension.lowercased() == "zip" else { throw ReadError.invalid }
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize else { throw ReadError.invalid }
        guard size <= limit else { throw ReadError.tooLarge }

        // All listing and reading commands see the same private copy even if a sync provider
        // replaces the original. Never extract an archive into the notes folder.
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("NoteObs-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false,
                                    attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let source = try FileHandle(forReadingFrom: url)
        defer { try? source.close() }
        let archive = folder.appendingPathComponent("snapshot.zip")
        let bytes = try boundedRead(source, limit: limit)
        guard bytes.count == size else { throw ReadError.invalid }
        try bytes.write(to: archive)

        let names = try listing(["-Z1"], archive)
        let metadata = try listing(["-Z", "-l", "--h", "--t"], archive)
        let slots = 0..<7
        let required = Set(slots.map { NoteExport.name($0) })
        let allowed = required.union(slots.map { NoteExport.name($0, conflict: true) })
        let unique = Set(names)
        guard names.count == unique.count, names.count == metadata.count,
              required.isSubset(of: unique), unique.isSubset(of: allowed) else { throw ReadError.invalid }

        var sizes: [String: Int] = [:]
        var remaining = limit
        for (name, line) in zip(names, metadata) {
            // Info-ZIP long format starts with the Unix mode, version, host and byte count.
            let fields = line.split(separator: " ")
            guard line.hasPrefix("-"), fields.count >= 5, let listed = fields.last, listed == name,
                  fields[4] == fields[4].lowercased(), let count = Int(fields[3]), count >= 0 else { throw ReadError.invalid }
            guard count <= remaining else { throw ReadError.tooLarge }
            remaining -= count
            sizes[name] = count
        }

        func readText(_ name: String) throws -> String {
            guard let size = sizes[name] else { throw ReadError.invalid }
            let data = try unzip(["-p", "-P", "", archive.path, name], limit: size)
            guard data.count == size else { throw ReadError.invalid }
            guard let text = String(data: data, encoding: .utf8) else { throw ReadError.unreadableText(name) }
            return text
        }
        let entries = try slots.map { index in
            let alternative = NoteExport.name(index, conflict: true)
            return Entry(id: index, text: try readText(NoteExport.name(index)),
                         conflict: unique.contains(alternative) ? try readText(alternative) : nil)
        }
        return NoteArchive(entries: entries)
    }

    private static func listing(_ arguments: [String], _ archive: URL) throws -> [String] {
        let data = try unzip(arguments + [archive.path], limit: 8192)
        guard let output = String(data: data, encoding: .ascii) else { throw ReadError.invalid }
        return output.split(separator: "\n").map(String.init)
    }

    /// Read only stdout, including for the contents of individual files. Bound the output
    /// independently of the size declared by the archive and require a successful CRC check.
    private static func unzip(_ arguments: [String], limit: Int) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = arguments
        process.environment = ["LC_ALL": "C"]
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = pipe
        try process.run()
        let result: Data
        do {
            result = try boundedRead(pipe.fileHandleForReading, limit: limit)
        } catch {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw ReadError.invalid }
        return result
    }

    private static func boundedRead(_ handle: FileHandle, limit: Int) throws -> Data {
        var result = Data()
        while let chunk = try handle.read(upToCount: min(65_536, limit - result.count + 1)), !chunk.isEmpty {
            guard chunk.count <= limit - result.count else { throw ReadError.tooLarge }
            result.append(chunk)
        }
        return result
    }
}
