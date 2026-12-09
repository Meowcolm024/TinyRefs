import Foundation
import GRDB

extension SQLiteLibrary {
    @discardableResult
    public func attachFile(at source: URL, to referenceID: UUID) async throws -> AttachmentRecord {
        try await withFileLock { db in
            try Self.requireActiveReference(referenceID, in: db)
            let input = source.resolvingSymlinksInPath()
            let filename = source.lastPathComponent
            guard source.isFileURL, LibraryFiles.isBasename(filename),
                  try files.fileType(at: input) == .typeRegular else {
                throw LibraryError.invalidAttachmentSource(source.path)
            }

            let id = UUID()
            var row = AttachmentRow(
                id: id,
                referenceID: referenceID,
                relativePath: "attachments/\(id.databaseKey)/\(filename)",
                originalFilename: filename
            )
            let stage = try files.stage()
            try FileManager.default.copyItem(at: input, to: stage.appendingPathComponent(filename))
            try FileManager.default.moveItem(at: stage, to: files.attachmentDirectory(for: id))
            try db.inTransaction {
                row.position = try Self.nextAttachmentPosition(for: referenceID, in: db)
                try row.insert(db)
                return .commit
            }
            return row.attachment
        }
    }

    public func detachAttachment(id: UUID) async throws {
        try await withFileLock { db in
            let row = try Self.requireAttachment(id, in: db)
            try Self.requireActiveReference(row.referenceID, in: db)
            try db.inTransaction {
                guard try row.delete(db) else { throw LibraryError.attachmentNotFound(id) }
                return .commit
            }
            try files.removeAfterCommit([files.attachmentDirectory(for: id)])
        }
    }

    @discardableResult
    public func reassignAttachment(id: UUID, to referenceID: UUID) async throws -> AttachmentRecord {
        try await withFileLock { db in
            var row = try Self.requireAttachment(id, in: db)
            try Self.requireActiveReference(row.referenceID, in: db)
            if row.referenceID != referenceID {
                try Self.requireActiveReference(referenceID, in: db)
                row.referenceID = referenceID
                try db.inTransaction {
                    row.position = try Self.nextAttachmentPosition(for: referenceID, in: db)
                    try row.update(db, columns: [AttachmentRow.CodingKeys.referenceID, .position])
                    return .commit
                }
            }
            return row.attachment
        }
    }

    public func moveAttachment(id: UUID, direction: AttachmentMoveDirection) async throws {
        try await moveAttachment(id: id, offset: direction == .up ? -1 : 1)
    }

    /// Moves an attachment by a signed offset within its active reference's order.
    /// Offsets that extend past either end move the attachment to that end.
    public func moveAttachment(id: UUID, offset: Int) async throws {
        try await database.write { db in
            let row = try Self.requireAttachment(id, in: db)
            try Self.requireActiveReference(row.referenceID, in: db)
            var ordered = try Self.orderedAttachmentRows(for: row.referenceID, in: db)
            guard let index = ordered.firstIndex(where: { $0.id == id }) else {
                throw LibraryError.attachmentNotFound(id)
            }
            let boundedOffset = min(max(offset, -index), ordered.count - 1 - index)
            guard boundedOffset != 0 else { return }
            let attachment = ordered.remove(at: index)
            ordered.insert(attachment, at: index + boundedOffset)
            for (position, var attachment) in ordered.enumerated() where attachment.position != position {
                attachment.position = position
                try attachment.update(db, columns: [AttachmentRow.CodingKeys.position])
            }
        }
    }

    public func attachmentFile(for referenceID: UUID, attachmentID: UUID? = nil) async throws -> URL {
        try await withFileLock { db in
            _ = try Self.requireReference(referenceID, in: db)
            if let attachmentID {
                let row = try Self.requireAttachment(attachmentID, in: db)
                guard row.referenceID == referenceID else { throw LibraryError.attachmentNotFound(attachmentID) }
                guard let file = try files.availableFile(for: row.attachment) else {
                    throw LibraryError.missingAttachmentFile(row.originalFilename)
                }
                return file
            }

            for attachment in try Self.attachmentRecords(for: referenceID, in: db) {
                if let file = try files.availableFile(for: attachment) { return file }
            }
            throw LibraryError.noAvailableAttachments(referenceID)
        }
    }

    static func attachmentRecords(for referenceID: UUID, in db: Database) throws -> [AttachmentRecord] {
        try orderedAttachmentRows(for: referenceID, in: db).map(\.attachment)
    }

    private static func orderedAttachmentRows(for referenceID: UUID, in db: Database) throws -> [AttachmentRow] {
        try AttachmentRow.filter(AttachmentRow.CodingKeys.referenceID == referenceID.databaseKey)
            .order(AttachmentRow.CodingKeys.position, AttachmentRow.CodingKeys.originalFilename, AttachmentRow.CodingKeys.id)
            .fetchAll(db)
    }

    static func nextAttachmentPosition(for referenceID: UUID, in db: Database) throws -> Int {
        let nextPosition = max(AttachmentRow.CodingKeys.position) + 1
        return try AttachmentRow.filter(AttachmentRow.CodingKeys.referenceID == referenceID.databaseKey)
            .select(nextPosition, as: Int.self)
            .fetchOne(db) ?? 0
    }

    private static func requireAttachment(_ id: UUID, in db: Database) throws -> AttachmentRow {
        guard let row = try AttachmentRow.fetchOne(db, key: id.databaseKey) else {
            throw LibraryError.attachmentNotFound(id)
        }
        return row
    }

    private static func requireActiveReference(_ id: UUID, in db: Database) throws {
        guard try requireReference(id, in: db).trashedAt == nil else {
            throw LibraryError.referenceInTrash(id)
        }
    }
}
