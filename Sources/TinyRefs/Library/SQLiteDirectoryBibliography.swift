import Foundation
import GRDB

extension SQLiteLibrary {
    /// Writes an Apple Archive containing a portable bibliography and returns missing attachments.
    public func exportBibliographyArchive(
        _ selection: BibliographyExportSelection, to destination: URL
    ) async throws -> [AttachmentRecord] {
        let destination = destination.standardizedFileURL
        guard destination.isFileURL, destination.pathExtension.lowercased() == "aar" else {
            throw DirectoryBibliographyError.invalid("Choose a destination with the .aar extension.")
        }
        guard try files.fileType(at: destination) == nil else { throw LibraryError.libraryLocationExists(destination) }
        let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
        let stage = try BibliographyTemporaryDirectory(in: parent)
        defer { withExtendedLifetime(stage) {} }
        let contents = stage.url.appendingPathComponent("contents", isDirectory: true)
        let archive = stage.url.appendingPathComponent("references.aar")
        let missing = try await exportDirectoryBibliography(selection, to: contents)
        try BibliographyArchive.write(directory: contents, to: archive)
        try LibraryFiles.publishNewItem(archive, to: parent.appendingPathComponent(destination.lastPathComponent))
        return missing
    }

    /// Exports active references to a new folder, returning the attachments whose files were missing.
    func exportDirectoryBibliography(
        _ selection: BibliographyExportSelection, to destination: URL
    ) async throws -> [AttachmentRecord] {
        try await withFileLock { db in
            let manager = FileManager.default
            let destination = destination.standardizedFileURL
            let parent = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            var relationship: FileManager.URLRelationship = .other
            try manager.getRelationship(&relationship, ofDirectoryAt: files.directory.resolvingSymlinksInPath(), toItemAt: parent)
            guard relationship == .other else {
                throw DirectoryBibliographyError.invalid("Choose an export location outside the source library.")
            }
            guard try files.fileType(at: destination) == nil else {
                throw LibraryError.libraryLocationExists(destination)
            }

            let stage = parent.appendingPathComponent(".TinyRefs-export-\(UUID())", isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            var missing: [AttachmentRecord] = []
            do {
                try db.inTransaction(.deferred) {
                    let references: [BibliographicReference]
                    switch selection {
                    case .scope(.trash):
                        throw DirectoryBibliographyError.invalid("Restore references from Trash before exporting them.")
                    case .scope(let scope):
                        if case .collection(let id) = scope { _ = try Self.requireCollection(id, in: db) }
                        references = try Self.references(in: scope, db: db)
                    case .references(let ids):
                        var seen: Set<UUID> = []
                        references = try Self.activeReferences(ids: ids.filter { seen.insert($0).inserted }, in: db)
                    }

                    let preferred = references.map {
                        DirectoryBibliographyNames.preferred($0.metadata.citationKey, fallback: "Reference", preservingExtension: false)
                    }
                    let folders = DirectoryBibliographyNames.unique(preferred,
                        reserving: [DirectoryBibliographyManifest.filename], preservingExtension: false)
                    var exported: [DirectoryBibliographyManifest.Reference] = []
                    var includedCollections: Set<UUID> = []

                    for (reference, folderName) in zip(references, folders) {
                        let folder = stage.appendingPathComponent(folderName, isDirectory: true)
                        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
                        let bib = folderName + ".bib"
                        let bibliography = try BibLaTeX.serialize([reference.metadata])
                        try Data(bibliography.utf8).write(to: folder.appendingPathComponent(bib))

                        let records = try Self.attachmentRecords(for: reference.id, in: db)
                        let preferredFiles = records.map {
                            DirectoryBibliographyNames.preferred($0.originalFilename, fallback: "Attachment", preservingExtension: true)
                        }
                        let filenames = DirectoryBibliographyNames.unique(preferredFiles, reserving: [bib], preservingExtension: true)
                        let attachments = try zip(records, filenames).map { record, filename in
                            guard let source = try files.availableFile(for: record) else {
                                missing.append(record)
                                return DirectoryBibliographyManifest.Attachment(file: nil, originalFilename: record.originalFilename)
                            }
                            try manager.copyItem(at: source, to: folder.appendingPathComponent(filename))
                            return DirectoryBibliographyManifest.Attachment(file: filename, originalFilename: record.originalFilename)
                        }

                        let memberships = try Self.exportedMemberships(for: reference.id, selection: selection, db: db)
                        includedCollections.formUnion(memberships)
                        exported.append(.init(bib: folderName + "/" + bib, attachments: attachments,
                                              collectionIDs: memberships.map(\.databaseKey)))
                    }

                    let collections = try Self.exportedCollections(selection, including: includedCollections, db: db)
                    let manifest = DirectoryBibliographyManifest(
                        format: DirectoryBibliographyManifest.formatName, schemaVersion: DirectoryBibliographyManifest.version,
                        references: exported, collections: collections
                    )
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                    try encoder.encode(manifest).write(to: stage.appendingPathComponent(DirectoryBibliographyManifest.filename))
                    return .commit
                }
                try LibraryFiles.publishNewItem(stage, to: parent.appendingPathComponent(destination.lastPathComponent))
                return missing
            } catch {
                try Self.cleanDirectoryBibliographyFiles([stage], after: error)
                throw error
            }
        }
    }

    /// Imports the bibliography and manifest in one transaction. Resolution indices refer to the unfiltered archive.
    @discardableResult
    public func importDirectoryBibliography(
        _ source: DirectoryBibliographyImport, into collectionID: UUID? = nil,
        skipping: Set<Int> = [], citationKeys: [Int: String] = [:],
        overwriting: [Int: BibliographicReference] = [:], replacingAttachments: Set<Int> = []
    ) async throws -> [BibliographicReference] {
        defer { withExtendedLifetime(source) {} }
        return try await withFileLock { db in
            let manager = FileManager.default
            let indices = source.entries.indices.filter { !skipping.contains($0) }
            let entries = indices.map { index in
                var metadata = source.entries[index].metadata
                if let key = citationKeys[index] { metadata.citationKey = key }
                return metadata
            }
            let reviewed = Dictionary(uniqueKeysWithValues: indices.enumerated().compactMap { offset, index in
                overwriting[index].map { (offset, $0) }
            })
            var imported: [BibliographicReference] = []
            var staged: [URL] = []
            var obsolete: [URL] = []
            do {
                try db.inTransaction {
                    imported = try Self.importReferences(entries, into: collectionID, overwriting: reviewed, db: db)
                    let collectionIDs = try Self.importDirectoryCollections(source.collections, db: db)

                    for (reference, index) in zip(imported, indices) {
                        let entry = source.entries[index]
                        for id in entry.collectionIDs {
                            guard let localID = collectionIDs[id] else {
                                throw DirectoryBibliographyError.invalid("Unknown collection in the manifest.")
                            }
                            try MembershipRow(collectionID: localID, referenceID: reference.id).insert(db, onConflict: .ignore)
                        }
                        let firstPosition: Int
                        if overwriting[index] == nil {
                            firstPosition = 0
                        } else if replacingAttachments.contains(index) {
                            let old = try Self.attachmentRecords(for: reference.id, in: db)
                            obsolete.append(contentsOf: old.map { files.attachmentDirectory(for: $0.id) })
                            try AttachmentRow.filter(AttachmentRow.CodingKeys.referenceID == reference.id.databaseKey)
                                .deleteAll(db)
                            firstPosition = 0
                        } else {
                            firstPosition = try Self.nextAttachmentPosition(for: reference.id, in: db)
                        }
                        for (offset, attachment) in entry.attachments.enumerated() {
                            let id = UUID()
                            let filename = attachment.originalFilename
                            let target = files.attachmentDirectory(for: id)
                            if let name = attachment.file {
                                let folder = source.directory.appendingPathComponent(entry.folderName, isDirectory: true)
                                let file = folder.appendingPathComponent(name)
                                guard try files.fileType(at: source.directory) == .typeDirectory,
                                      try files.fileType(at: folder) == .typeDirectory,
                                      try files.fileType(at: file) == .typeRegular else {
                                    throw DirectoryBibliographyError.invalid("Attachment ‘\(name)’ is no longer available.")
                                }
                                try manager.createDirectory(at: target, withIntermediateDirectories: false)
                                staged.append(target)
                                let copy = target.appendingPathComponent(filename)
                                try manager.copyItem(at: file, to: copy)
                                guard try files.fileType(at: copy) == .typeRegular else {
                                    throw DirectoryBibliographyError.invalid("Attachment ‘\(name)’ is not a regular file.")
                                }
                            }
                            try AttachmentRow(id: id, referenceID: reference.id,
                                              relativePath: "attachments/\(id.databaseKey)/\(filename)",
                                              originalFilename: filename, position: firstPosition + offset).insert(db)
                        }
                    }
                    return .commit
                }
            } catch {
                try Self.cleanDirectoryBibliographyFiles(staged, after: error)
                throw error
            }
            try files.removeAfterCommit(obsolete)
            return imported
        }
    }

    private static func exportedMemberships(
        for id: UUID, selection: BibliographyExportSelection, db: Database
    ) throws -> [UUID] {
        switch selection {
        case .scope(.unfiled), .scope(.trash): return []
        case .scope(.collection(let collectionID)): return [collectionID]
        case .scope(.library), .references:
            return try MembershipRow.filter(MembershipRow.CodingKeys.referenceID == id.databaseKey)
                .order(MembershipRow.CodingKeys.collectionID)
                .fetchAll(db).map(\.collectionID)
        }
    }

    private static func exportedCollections(
        _ selection: BibliographyExportSelection, including memberships: Set<UUID>, db: Database
    ) throws -> [DirectoryBibliographyManifest.Collection] {
        let all = try CollectionRow.order(CollectionRow.CodingKeys.name).fetchAll(db)
        let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
        var included: Set<UUID> = []
        switch selection {
        case .scope(.library): included = Set(byID.keys)
        case .scope(.collection(let id)): included.insert(id)
        default: break
        }
        included.formUnion(memberships)
        var pending = Array(included)
        while let id = pending.popLast() {
            if let parent = byID[id]?.parentID, included.insert(parent).inserted { pending.append(parent) }
        }
        return all.filter { included.contains($0.id) }.map {
            .init(id: $0.id.databaseKey, name: $0.name, parentID: $0.parentID?.databaseKey)
        }
    }

    private static func importDirectoryCollections(
        _ collections: [DirectoryBibliographyManifest.Collection], db: Database
    ) throws -> [String: UUID] {
        var ids: [String: UUID] = [:]
        for collection in collections {
            let parent = collection.parentID.flatMap { ids[$0] }
            let local: CollectionRow
            if let existing = try CollectionRow.filter(CollectionRow.CodingKeys.name == collection.name).fetchOne(db) {
                guard existing.parentID == parent else {
                    throw DirectoryBibliographyError.invalid("Collection ‘\(collection.name)’ already exists under a different parent.")
                }
                local = existing
            } else {
                local = CollectionRow(id: UUID(), name: collection.name, parentID: parent)
                try local.insert(db)
            }
            ids[collection.id] = local.id
        }
        return ids
    }

    private static func cleanDirectoryBibliographyFiles(_ urls: [URL], after original: any Error) throws {
        var failures: [String] = []
        for url in urls {
            do { try FileManager.default.removeItem(at: url) }
            catch { failures.append("‘\(url.path)’: \(error.localizedDescription)") }
        }
        if !failures.isEmpty {
            throw DirectoryBibliographyError.cleanupFailed(original.localizedDescription, failures.joined(separator: "\n"))
        }
    }
}

