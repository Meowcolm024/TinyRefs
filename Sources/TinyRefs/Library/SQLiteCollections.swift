import Foundation
import GRDB

extension SQLiteLibrary {
    public func collections() async throws -> [LibraryCollection] {
        try await database.read { db in
            try CollectionRow.order(CollectionRow.CodingKeys.name).fetchAll(db).map(\.collection)
        }
    }

    public func memberships(for referenceID: UUID) async throws -> [CollectionMembership] {
        try await database.read { db in
            try MembershipRow.filter(MembershipRow.CodingKeys.referenceID == referenceID.databaseKey)
                .order(MembershipRow.CodingKeys.collectionID)
                .fetchAll(db)
                .map(\.membership)
        }
    }

    @discardableResult
    public func createCollection(named name: String, parentID: UUID? = nil) async throws -> LibraryCollection {
        try Self.validateCollectionName(name)
        let collection = CollectionRow(id: UUID(), name: name, parentID: parentID)
        do {
            try await database.write { db in
                if let parentID { _ = try Self.requireCollection(parentID, in: db) }
                try collection.insert(db)
            }
        } catch let error as DatabaseError where error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            throw LibraryError.duplicateCollectionName(name)
        }
        return collection.collection
    }

    public func renameCollection(id: UUID, to name: String) async throws {
        try Self.validateCollectionName(name)
        do {
            try await database.write { db in
                var collection = try Self.requireCollection(id, in: db)
                collection.name = name
                try collection.update(db, columns: [CollectionRow.CodingKeys.name])
            }
        } catch let error as DatabaseError where error.extendedResultCode == .SQLITE_CONSTRAINT_UNIQUE {
            throw LibraryError.duplicateCollectionName(name)
        }
    }

    public func deleteCollection(id: UUID) async throws {
        try await database.write { db in
            guard try CollectionRow.deleteOne(db, key: id.databaseKey) else {
                throw LibraryError.collectionNotFound(id)
            }
        }
    }

    public func moveCollection(id: UUID, to parentID: UUID?) async throws {
        try await database.write { db in
            var collection = try Self.requireCollection(id, in: db)
            var ancestorID = parentID
            var visited: Set<UUID> = [id]
            while let ancestor = ancestorID {
                guard visited.insert(ancestor).inserted else { throw LibraryError.collectionCycle(id) }
                ancestorID = try Self.requireCollection(ancestor, in: db).parentID
            }
            collection.parentID = parentID
            try collection.update(db, columns: [CollectionRow.CodingKeys.parentID])
        }
    }

    public func setMembership(_ membership: CollectionMembership, isMember: Bool) async throws {
        try await setMemberships(for: [membership.referenceID], in: membership.collectionID, isMember: isMember)
    }

    public func addReferences(_ referenceIDs: [UUID], to collectionID: UUID) async throws {
        try await setMemberships(for: referenceIDs, in: collectionID, isMember: true)
    }

    public func removeReferences(_ referenceIDs: [UUID], from collectionID: UUID) async throws {
        try await setMemberships(for: referenceIDs, in: collectionID, isMember: false)
    }

    public func removeReferencesFromAllCollections(_ referenceIDs: [UUID]) async throws {
        guard !referenceIDs.isEmpty else { return }
        try await database.write { db in
            for id in referenceIDs {
                let reference = try Self.requireReference(id, in: db)
                guard reference.trashedAt == nil else { throw LibraryError.referenceInTrash(id) }
                try MembershipRow.filter(MembershipRow.CodingKeys.referenceID == id.databaseKey).deleteAll(db)
            }
        }
    }

    private func setMemberships(for referenceIDs: [UUID], in collectionID: UUID, isMember: Bool) async throws {
        guard !referenceIDs.isEmpty else { return }
        try await database.write { db in
            _ = try Self.requireCollection(collectionID, in: db)
            for id in referenceIDs {
                let reference = try Self.requireReference(id, in: db)
                guard reference.trashedAt == nil else { throw LibraryError.referenceInTrash(id) }
                if isMember {
                    let record = MembershipRow(collectionID: collectionID, referenceID: id)
                    try record.insert(db, onConflict: .ignore)
                } else {
                    try MembershipRow
                        .filter(MembershipRow.CodingKeys.collectionID == collectionID.databaseKey)
                        .filter(MembershipRow.CodingKeys.referenceID == id.databaseKey)
                        .deleteAll(db)
                }
            }
        }
    }

    private static func validateCollectionName(_ name: String) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw LibraryError.blankCollectionName
        }
    }

    static func requireCollection(_ id: UUID, in db: Database) throws -> CollectionRow {
        guard let collection = try CollectionRow.fetchOne(db, key: id.databaseKey) else {
            throw LibraryError.collectionNotFound(id)
        }
        return collection
    }
}
