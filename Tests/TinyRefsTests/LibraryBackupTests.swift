import Foundation
import GRDB
import Testing
@testable import TinyRefs

@Test func backupOpensIndependentlyWithReferencesCollectionsAndAttachments() async throws {
    try await withTemporaryLibrary { _, directory in
        let source = try SQLiteLibrary.create(at: directory.appendingPathComponent("Source"))
        let journalMode = try await source.database.writeWithoutTransaction { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode = WAL")
        }
        #expect(journalMode == "wal")
        let reference = try await source.createReference(.init(citationKey: "Paper", entryType: "article"))
        let collection = try await source.createCollection(named: "Reading")
        let membership = CollectionMembership(collectionID: collection.id, referenceID: reference.id)
        try await source.setMembership(membership, isMember: true)
        let file = directory.appendingPathComponent("Reading notes.txt")
        let bytes = Data("Notes for later".utf8)
        try bytes.write(to: file)
        let attachment = try await source.attachFile(at: file, to: reference.id)
        let missing = try await source.attachFile(at: file, to: reference.id)
        let missingURL = try await source.attachmentFile(for: reference.id, attachmentID: missing.id)
        try FileManager.default.removeItem(at: missingURL)
        try await source.moveReferenceToTrash(id: reference.id)

        let destination = directory.appendingPathComponent("Backup", isDirectory: true)
        #expect(try await source.backup(to: destination) == [missing])
        try await source.restoreReference(id: reference.id)
        try await source.detachAttachment(id: attachment.id)

        let backup = try SQLiteLibrary(existingAt: destination)
        #expect(try await backup.references(in: .trash).map(\.id) == [reference.id])
        #expect(try await backup.collections() == [collection])
        #expect(try await backup.memberships(for: reference.id) == [membership])
        #expect(try await Set(backup.attachments(for: reference.id).map(\.id)) == [attachment.id, missing.id])
        let copiedFile = try await backup.attachmentFile(for: reference.id, attachmentID: attachment.id)
        #expect(try Data(contentsOf: copiedFile) == bytes)
    }
}

@Test func backupRefusesExistingDestinationsAndFoldersInsideTheSourceLibrary() async throws {
    try await withTemporaryLibrary { _, directory in
        let sourceURL = directory.appendingPathComponent("Source", isDirectory: true)
        let source = try SQLiteLibrary.create(at: sourceURL)
        let alias = directory.appendingPathComponent("Alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sourceURL)
        await #expect(throws: LibraryError.backupInsideLibrary) {
            try await source.backup(to: alias.appendingPathComponent("Backup"))
        }

        let existing = directory.appendingPathComponent("Existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existing, withIntermediateDirectories: false)
        let original = existing.appendingPathComponent("keep.txt")
        let bytes = Data("Keep this file".utf8)
        try bytes.write(to: original)
        await #expect(throws: LibraryError.libraryLocationExists(existing)) {
            try await source.backup(to: existing)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: existing.path) == ["keep.txt"])
        #expect(try Data(contentsOf: original) == bytes)
    }
}

@Test func failedBackupRemovesItsTemporaryFolder() async throws {
    try await withTemporaryLibrary { _, directory in
        let source = try SQLiteLibrary.create(at: directory.appendingPathComponent("Source"))
        let reference = try await source.createReference(.init(citationKey: "Paper", entryType: "article"))
        let file = directory.appendingPathComponent("Notes.txt")
        try Data().write(to: file)
        let attachment = try await source.attachFile(at: file, to: reference.id)
        let managed = try await source.attachmentFile(for: reference.id, attachmentID: attachment.id)
        try FileManager.default.removeItem(at: managed)
        try FileManager.default.createSymbolicLink(at: managed, withDestinationURL: file)

        let names = try Set(FileManager.default.contentsOfDirectory(atPath: directory.path))
        let destination = directory.appendingPathComponent("Backup", isDirectory: true)
        await #expect(throws: LibraryError.invalidManagedPath(managed.path)) {
            try await source.backup(to: destination)
        }
        #expect(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)) == names)
    }
}
