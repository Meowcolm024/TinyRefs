import AppleArchive
import Foundation
import OSLog
import System

final class BibliographyTemporaryDirectory: Sendable {
    let url: URL

    init(in parent: URL = FileManager.default.temporaryDirectory) throws {
        url = parent.appendingPathComponent(".TinyRefs-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit {
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Logger(subsystem: "org.tinyrefs", category: "Archive")
                .error("Could not remove temporary archive directory: \(error.localizedDescription)")
        }
    }
}

enum BibliographyArchive {
    private static let headerKeys = "TYP,PAT,DAT"

    static func write(directory: URL, to destination: URL) throws {
        guard let keys = ArchiveHeader.FieldKeySet(headerKeys) else {
            throw DirectoryBibliographyError.invalid("Couldn’t configure the Apple Archive encoder.")
        }
        try ArchiveByteStream.withFileStream(path: FilePath(destination.path), mode: .writeOnly,
                                            options: [.create, .exclusiveCreate], permissions: [.ownerRead, .ownerWrite]) { file in
            try ArchiveByteStream.withCompressionStream(using: .lzfse, writingTo: file) { compressed in
                try ArchiveStream.withEncodeStream(writingTo: compressed) { archive in
                    try archive.writeDirectoryContents(archiveFrom: FilePath(directory.path), keySet: keys)
                }
            }
        }
    }

    static func extract(_ source: URL, to destination: URL) throws {
        let allowed = Set(headerKeys.split(separator: ",").map(String.init))
        var seen: Set<String> = []
        var invalidEntry: String?
        let filter: ArchiveHeader.EntryFilter = { message, path, data in
            if message == .extractFail {
                invalidEntry = path.string
                return .cancel
            }
            guard message == .extractBegin else { return .ok }
            guard case .header(let header) = data,
                  validate(header, allowed: allowed, seen: &seen) else {
                invalidEntry = path.string
                return .cancel
            }
            return .ok
        }

        do {
            try ArchiveByteStream.withFileStream(path: FilePath(source.path), mode: .readOnly,
                                                options: [.noFollow], permissions: []) { file in
                try ArchiveByteStream.withDecompressionStream(readingFrom: file) { decompressed in
                    try ArchiveStream.withDecodeStream(readingFrom: decompressed, threadCount: 1) { archive in
                        try ArchiveStream.withExtractStream(extractingTo: FilePath(destination.path),
                                                            selectUsing: filter, threadCount: 1) { output in
                            _ = try ArchiveStream.process(readingFrom: archive, writingTo: output, threadCount: 1)
                        }
                    }
                }
            }
        } catch {
            if let invalidEntry {
                throw DirectoryBibliographyError.invalid("Invalid or repeated entry ‘\(invalidEntry)’ in the Apple Archive.")
            }
            throw error
        }
        if let invalidEntry {
            throw DirectoryBibliographyError.invalid("Invalid or repeated entry ‘\(invalidEntry)’ in the Apple Archive.")
        }
    }

    private static func validate(_ header: ArchiveHeader, allowed: Set<String>, seen: inout Set<String>) -> Bool {
        var keys: Set<String> = []
        var rawPath: String?
        for field in header {
            let key = field.key.description
            guard allowed.contains(key), keys.insert(key).inserted else { return false }
            if case .string(_, let path) = field, key == "PAT" { rawPath = path }
        }
        guard let rawPath, let type = header.entryType else { return false }
        if rawPath.isEmpty || rawPath == "." {
            return type == .directory && seen.insert(".").inserted
        }

        let components = rawPath.components(separatedBy: "/")
        guard components.allSatisfy(DirectoryBibliographyNames.isExportName) else { return false }
        switch (type, components.count) {
        case (.directory, 1):
            guard DirectoryBibliographyNames.collisionKey(rawPath) != DirectoryBibliographyManifest.filename else { return false }
        case (.regularFile, 1):
            guard rawPath == DirectoryBibliographyManifest.filename else { return false }
        case (.regularFile, 2):
            guard DirectoryBibliographyNames.collisionKey(components[0]) != DirectoryBibliographyManifest.filename else { return false }
        default:
            return false
        }
        return seen.insert(DirectoryBibliographyNames.collisionKey(rawPath)).inserted
    }
}
