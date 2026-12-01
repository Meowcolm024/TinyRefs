import Darwin
import Foundation
import GRDB

extension SQLiteLibrary {
    /// Creates a standalone copy in a new folder and returns attachment records whose files were missing.
    public func backup(to destination: URL) async throws -> [AttachmentRecord] {
        try await withFileLock { db in
            let manager = FileManager.default
            let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            var relationship: FileManager.URLRelationship = .other
            try manager.getRelationship(&relationship, ofDirectoryAt: files.directory.resolvingSymlinksInPath(), toItemAt: parent)
            guard relationship == .other else { throw LibraryError.backupInsideLibrary }
            guard try files.fileType(at: destination) == nil else {
                throw LibraryError.libraryLocationExists(destination)
            }

            let stage = parent.appendingPathComponent(".TinyRefs-backup-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            do {
                let backupFiles = LibraryFiles(directory: stage)
                try manager.createDirectory(at: backupFiles.attachments, withIntermediateDirectories: false)
                let snapshot = try DatabaseQueue(path: stage.appendingPathComponent(Self.databaseFilename).path)
                let attachments = try snapshot.writeWithoutTransaction { copy in
                    try db.backup(to: copy)
                    return try AttachmentRow.order(AttachmentRow.CodingKeys.id).fetchAll(copy).map(\.attachment)
                }
                try snapshot.close()

                var missing: [AttachmentRecord] = []
                for attachment in attachments {
                    guard let source = try files.availableFile(for: attachment) else {
                        missing.append(attachment)
                        continue
                    }
                    let folder = backupFiles.attachmentDirectory(for: attachment.id)
                    try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                    try manager.copyItem(at: source, to: folder.appendingPathComponent(source.lastPathComponent))
                }

                // Publish on the same volume without replacing a concurrently created destination.
                let target = parent.appendingPathComponent(destination.lastPathComponent, isDirectory: true)
                if renamex_np(stage.path, target.path, UInt32(RENAME_EXCL)) != 0 {
                    let code = errno
                    if code == EEXIST { throw LibraryError.libraryLocationExists(destination) }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: target.path])
                }
                return missing
            } catch let backupError {
                do { try manager.removeItem(at: stage) } catch {
                    throw LibraryError.backupCleanupFailed(stage, backupError.localizedDescription, error.localizedDescription)
                }
                throw backupError
            }
        }
    }
}
