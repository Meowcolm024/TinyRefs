import Foundation

public enum BibliographyExportSelection: Sendable {
    case scope(ReferenceScope)
    case references([UUID])
}

struct DirectoryBibliographyManifest: Codable {
    static let filename = "manifest.json"
    static let formatName = "tinyrefs-export"
    static let version = 1

    struct Reference: Codable {
        let bib: String
        let attachments: [Attachment]
        let collectionIDs: [String]

        enum CodingKeys: String, CodingKey {
            case bib, attachments
            case collectionIDs = "collection_ids"
        }
    }

    struct Attachment: Codable, Sendable {
        let file: String?
        let originalFilename: String

        enum CodingKeys: String, CodingKey {
            case file
            case originalFilename = "original_filename"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(file, forKey: .file)
            try container.encode(originalFilename, forKey: .originalFilename)
        }
    }

    struct Collection: Codable, Sendable {
        let id: String
        let name: String
        let parentID: String?

        enum CodingKeys: String, CodingKey {
            case id, name
            case parentID = "parent_id"
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(name, forKey: .name)
            try container.encode(parentID, forKey: .parentID)
        }
    }

    let format: String
    let schemaVersion: Int
    let references: [Reference]
    let collections: [Collection]

    enum CodingKeys: String, CodingKey {
        case format, references, collections
        case schemaVersion = "schema_version"
    }

    struct Header: Decodable {
        let format: String
        let schemaVersion: Int

        enum CodingKeys: String, CodingKey {
            case format
            case schemaVersion = "schema_version"
        }
    }
}

/// A validated directory export that can be submitted to an existing library.
public struct DirectoryBibliographyImport: Sendable {
    struct Entry: Sendable {
        let metadata: ReferenceMetadata
        let folderName: String
        let attachments: [DirectoryBibliographyManifest.Attachment]
        let collectionIDs: [String]
    }

    public let directory: URL
    private let extracted: BibliographyTemporaryDirectory?
    let entries: [Entry]
    let collections: [DirectoryBibliographyManifest.Collection]

    public var references: [ReferenceMetadata] { entries.map(\.metadata) }

    /// Identifies inputs that should be checked for an archive or an extracted manifest.
    public static func matches(_ source: URL) -> Bool {
        guard source.isFileURL else { return false }
        if source.pathExtension.lowercased() == "aar" { return true }
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    public func missingAttachmentNames(skipping: Set<Int> = []) -> [String] {
        entries.indices.filter { !skipping.contains($0) }.flatMap { index in
            entries[index].attachments.compactMap { $0.file == nil ? $0.originalFilename : nil }
        }
    }

    public init(contentsOf source: URL) throws {
        let files = LibraryFiles(directory: source.deletingLastPathComponent())
        if source.pathExtension.lowercased() == "aar", try files.fileType(at: source) == .typeRegular {
            let extracted = try BibliographyTemporaryDirectory()
            try BibliographyArchive.extract(source, to: extracted.url)
            try self.init(directory: extracted.url, extracted: extracted)
        } else {
            try self.init(directory: source, extracted: nil)
        }
    }

    private init(directory: URL, extracted: BibliographyTemporaryDirectory?) throws {
        let files = LibraryFiles(directory: directory)
        let manifestURL = directory.appendingPathComponent(DirectoryBibliographyManifest.filename)
        guard try files.fileType(at: directory) == .typeDirectory,
              try files.fileType(at: manifestURL) == .typeRegular else {
            throw DirectoryBibliographyError.invalid("Choose an export folder containing a regular manifest.json file.")
        }

        let data = try Data(contentsOf: manifestURL)
        let decoder = JSONDecoder()
        let header = try decoder.decode(DirectoryBibliographyManifest.Header.self, from: data)
        guard header.format == DirectoryBibliographyManifest.formatName else {
            throw DirectoryBibliographyError.invalid("This folder is not a TinyRefs directory export.")
        }
        guard header.schemaVersion == DirectoryBibliographyManifest.version else {
            throw DirectoryBibliographyError.invalid("TinyRefs does not support directory export version \(header.schemaVersion).")
        }
        let manifest = try decoder.decode(DirectoryBibliographyManifest.self, from: data)
        let collections = try Self.validateCollections(manifest.collections)
        let collectionIDs = Set(collections.map(\.id))
        var folders: Set<String> = [DirectoryBibliographyNames.collisionKey(DirectoryBibliographyManifest.filename)]
        let entries = try manifest.references.map { reference in
            let components = reference.bib.components(separatedBy: "/")
            guard components.count == 2, components.allSatisfy(DirectoryBibliographyNames.isExportName),
                  (components[1] as NSString).pathExtension.lowercased() == "bib",
                  folders.insert(DirectoryBibliographyNames.collisionKey(components[0])).inserted else {
                throw DirectoryBibliographyError.invalid("Invalid or repeated bibliography path ‘\(reference.bib)’.")
            }
            let folder = directory.appendingPathComponent(components[0], isDirectory: true)
            let bib = folder.appendingPathComponent(components[1])
            guard try files.fileType(at: folder) == .typeDirectory,
                  try files.fileType(at: bib) == .typeRegular else {
                throw DirectoryBibliographyError.invalid("Missing or invalid bibliography ‘\(reference.bib)’.")
            }
            guard Set(reference.collectionIDs).count == reference.collectionIDs.count,
                  reference.collectionIDs.allSatisfy(collectionIDs.contains) else {
                throw DirectoryBibliographyError.invalid("Invalid collection membership for ‘\(reference.bib)’.")
            }
            var names: Set<String> = [DirectoryBibliographyNames.collisionKey(components[1])]
            for attachment in reference.attachments {
                guard LibraryFiles.isBasename(attachment.originalFilename) else {
                    throw DirectoryBibliographyError.invalid("Invalid original attachment name in ‘\(reference.bib)’.")
                }
                if let name = attachment.file {
                    guard DirectoryBibliographyNames.isExportName(name),
                          names.insert(DirectoryBibliographyNames.collisionKey(name)).inserted,
                          try files.fileType(at: folder.appendingPathComponent(name)) == .typeRegular else {
                        throw DirectoryBibliographyError.invalid("Missing, invalid, or repeated attachment ‘\(name)’ in ‘\(reference.bib)’.")
                    }
                }
            }

            let candidates = try BibLaTeX.importCandidates(from: Data(contentsOf: bib))
            guard candidates.count == 1, let metadata = candidates.first else {
                throw DirectoryBibliographyError.invalid("Expected one BibLaTeX entry in ‘\(reference.bib)’.")
            }
            return Entry(metadata: metadata, folderName: components[0], attachments: reference.attachments,
                         collectionIDs: reference.collectionIDs)
        }
        self.directory = directory
        self.extracted = extracted
        self.entries = entries
        self.collections = collections
    }

    private static func validateCollections(
        _ collections: [DirectoryBibliographyManifest.Collection]
    ) throws -> [DirectoryBibliographyManifest.Collection] {
        var ids: Set<String> = []
        var names: Set<Data> = []
        for collection in collections {
            guard !collection.id.isEmpty, ids.insert(collection.id).inserted,
                  !collection.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  names.insert(Data(collection.name.utf8)).inserted else {
                throw DirectoryBibliographyError.invalid("The manifest contains an invalid or repeated collection.")
            }
        }
        let children = Dictionary(grouping: collections, by: \.parentID)
        var ordered = children[nil] ?? []
        var index = 0
        while index < ordered.count {
            ordered.append(contentsOf: children[ordered[index].id] ?? [])
            index += 1
        }
        guard ordered.count == collections.count else {
            throw DirectoryBibliographyError.invalid("Collections in the manifest have a missing parent or a cycle.")
        }
        return ordered
    }
}

enum DirectoryBibliographyError: LocalizedError {
    case invalid(String)
    case cleanupFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): message
        case .cleanupFailed(let original, let cleanup): "\(original) Cleanup failed: \(cleanup)"
        }
    }
}

enum DirectoryBibliographyNames {
    private static let unsafeCharacters = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)

    static func collisionKey(_ name: String) -> String {
        name.folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    static func isExportName(_ name: String) -> Bool {
        LibraryFiles.isBasename(name) && name.rangeOfCharacter(from: unsafeCharacters) == nil
    }

    static func preferred(_ name: String, fallback: String, preservingExtension: Bool) -> String {
        let cleaned = name.components(separatedBy: unsafeCharacters).joined(separator: "_")
        let visible = String(cleaned.drop(while: { $0 == "." })).trimmingCharacters(in: .whitespacesAndNewlines)
        return fitted(visible.isEmpty ? fallback : visible, preservingExtension: preservingExtension)
    }

    static func unique(_ names: [String], reserving reservedNames: [String], preservingExtension: Bool) -> [String] {
        let reserved = Set((names + reservedNames).map(collisionKey))
        var used = Set(reservedNames.map(collisionKey))
        return names.map { name in
            if used.insert(collisionKey(name)).inserted { return name }
            var number = 2
            while true {
                let candidate = fitted(name, suffix: " (\(number))", preservingExtension: preservingExtension)
                let key = collisionKey(candidate)
                if !reserved.contains(key), used.insert(key).inserted { return candidate }
                number += 1
            }
        }
    }

    private static func fitted(_ name: String, suffix: String = "", preservingExtension: Bool) -> String {
        let path = name as NSString
        let ext = preservingExtension ? path.pathExtension : ""
        let tail = ext.isEmpty || ext.utf8.count > 32 ? "" : ".\(ext)"
        let stem = tail.isEmpty ? name : path.deletingPathExtension
        // Leave space for a bibliography extension and for suffixes on common filesystems.
        let limit = 240 - suffix.utf8.count - tail.utf8.count
        var prefix = String.UnicodeScalarView()
        var bytes = 0
        for scalar in stem.unicodeScalars {
            let width = scalar.utf8.count
            guard bytes + width <= limit else { break }
            prefix.append(scalar)
            bytes += width
        }
        return String(prefix) + suffix + tail
    }
}
