import Foundation

public struct ReferenceMetadata: Codable, Equatable, Sendable {
    public var citationKey: String
    public var entryType: String
    /// Field names map to self-contained BibLaTeX expressions.
    public var fields: [String: String]

    private enum CodingKeys: String, CodingKey {
        case citationKey = "citation_key"
        case entryType = "entry_type"
        case fields
    }

    public init(citationKey: String, entryType: String, fields: [String: String] = [:]) {
        self.citationKey = citationKey
        self.entryType = entryType
        self.fields = fields
    }
}

public struct ReferenceChanges: Sendable {
    public var citationKey: String?
    public var entryType: String?
    public var fields: [String: String]
    public var removedFields: [String]

    public init(
        citationKey: String? = nil,
        entryType: String? = nil,
        fields: [String: String] = [:],
        removedFields: [String] = []
    ) {
        self.citationKey = citationKey
        self.entryType = entryType
        self.fields = fields
        self.removedFields = removedFields
    }
}

public struct BibliographicReference: Identifiable, Equatable, Sendable {
    public let id: UUID
    public var metadata: ReferenceMetadata
    public let trashedAt: Date?

    public init(id: UUID, metadata: ReferenceMetadata, trashedAt: Date? = nil) {
        self.id = id
        self.metadata = metadata
        self.trashedAt = trashedAt
    }
}

public struct LibraryCollection: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let parentID: UUID?

    public init(id: UUID, name: String, parentID: UUID? = nil) {
        self.id = id
        self.name = name
        self.parentID = parentID
    }
}

public struct CollectionMembership: Equatable, Sendable {
    public let collectionID: UUID
    public let referenceID: UUID

    public init(collectionID: UUID, referenceID: UUID) {
        self.collectionID = collectionID
        self.referenceID = referenceID
    }
}

public enum AttachmentMoveDirection: Sendable {
    case up, down
}

public struct AttachmentRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let referenceID: UUID
    public let relativePath: String
    public let originalFilename: String

    public init(id: UUID, referenceID: UUID, relativePath: String, originalFilename: String) {
        self.id = id
        self.referenceID = referenceID
        self.relativePath = relativePath
        self.originalFilename = originalFilename
    }
}

public struct PurgedReference: Sendable {
    public let recoveryURL: URL?
    public let missingAttachments: [AttachmentRecord]

    public init(recoveryURL: URL?, missingAttachments: [AttachmentRecord]) {
        self.recoveryURL = recoveryURL
        self.missingAttachments = missingAttachments
    }
}

public enum ReferenceScope: Hashable, Sendable {
    case library
    case unfiled
    case trash
    case collection(UUID)
}

public struct BibliographyImportConflicts: LocalizedError, Sendable {
    public struct Conflict: Sendable {
        public let citationKey: String
        public let existing: BibliographicReference?
        /// Zero-based positions in the submitted batch.
        public let incomingIndices: [Int]
    }

    public let conflicts: [Conflict]

    public var errorDescription: String? {
        conflicts.map { conflict in
            let key = conflict.citationKey.debugDescription
            if let existing = conflict.existing {
                return "Citation key \(key) is already used by reference \(existing.id.databaseKey)."
            }
            return "Citation key \(key) occurs more than once in the import."
        }.joined(separator: "\n")
    }
}

public enum LibraryError: LocalizedError, Equatable, Sendable {
    case invalidLibraryLocation(URL)
    case libraryLocationExists(URL)
    case backupInsideLibrary
    case backupCleanupFailed(URL, String, String)
    case referenceNotFound(UUID)
    case referenceInTrash(UUID)
    case referenceNotInTrash(UUID)
    case attachmentNotFound(UUID)
    case missingAttachmentFile(String)
    case noAvailableAttachments(UUID)
    case invalidAttachmentSource(String)
    case invalidManagedPath(String)
    case fileCleanupFailed(String, String)
    case collectionNotFound(UUID)
    case duplicateCitationKey(String)
    case duplicateCollectionName(String)
    case collectionCycle(UUID)
    case duplicateFieldName(String)
    case blankCitationKey
    case blankEntryType
    case blankFieldName
    case blankCollectionName

    public var errorDescription: String? {
        switch self {
        case .invalidLibraryLocation(let location):
            "Couldn’t find a TinyRefs library at ‘\(location.path)’. Choose a library folder or its library.sqlite file."
        case .libraryLocationExists(let location):
            "‘\(location.lastPathComponent)’ already exists in the chosen folder. Choose a different library name or location."
        case .backupInsideLibrary:
            "Choose a location outside the library folder for its backup."
        case .backupCleanupFailed(let folder, let backupError, let cleanupError):
            "The backup failed. \(backupError) The temporary folder at ‘\(folder.path)’ could not be removed. \(cleanupError)"
        case .referenceNotFound(let id):
            "Reference \(id.databaseKey) was not found."
        case .referenceInTrash(let id):
            "Restore reference \(id.databaseKey) from Trash before editing it."
        case .referenceNotInTrash(let id):
            "Move reference \(id.databaseKey) to the library Trash before purging it."
        case .attachmentNotFound(let id):
            "Attachment \(id.databaseKey) was not found."
        case .missingAttachmentFile(let name):
            "The managed file for attachment '\(name)' is missing."
        case .noAvailableAttachments(let id):
            "Reference \(id.databaseKey) has no available attachments."
        case .invalidAttachmentSource(let path):
            "Attachment source '\(path)' must be a readable regular file."
        case .invalidManagedPath(let path):
            "Unexpected file or directory at managed path '\(path)'."
        case .fileCleanupFailed(let path, let message):
            "The library change was saved. Cleanup of '\(path)' failed and will be retried when the library opens. \(message)"
        case .collectionNotFound(let id):
            "Collection \(id.databaseKey) was not found."
        case .duplicateCitationKey(let key):
            "Citation key '\(key)' is already in use."
        case .duplicateCollectionName(let name):
            "Collection '\(name)' already exists."
        case .collectionCycle:
            "Moving the collection there would create a cycle."
        case .duplicateFieldName(let name):
            "Field '\(name)' was specified more than once."
        case .blankCitationKey:
            "A citation key must contain a non-whitespace character."
        case .blankEntryType:
            "An entry type must contain a non-whitespace character."
        case .blankFieldName:
            "A field name must contain a non-whitespace character."
        case .blankCollectionName:
            "A collection name must contain a non-whitespace character."
        }
    }
}
