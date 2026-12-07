import Foundation
import Testing
import TinyRefs

@Test func bibliographyArchivePreservesNamesContentsAndCollectionScope() async throws {
    try await withTemporaryLibrary { _, directory in
        let source = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let target = try SQLiteLibrary(directory: directory.appendingPathComponent("Target"))
        let parent = try await source.createCollection(named: "Topics")
        let child = try await source.createCollection(named: "Type Theory", parentID: parent.id)
        let unrelated = try await source.createCollection(named: "Other")
        let entry = try await source.createReference(.init(citationKey: "Example", entryType: "article",
                                                          fields: ["custom_note": "{{Keep} this}"]))
        let sameFolderName = try await source.createReference(.init(citationKey: "example", entryType: "book"))
        let excluded = try await source.createReference(.init(citationKey: "Excluded", entryType: "book"))
        try await source.addReferences([entry.id, sameFolderName.id], to: child.id)
        try await source.addReferences([entry.id, excluded.id], to: unrelated.id)

        let names = ["paper.pdf", "paper.pdf", "paper (2).pdf", "Example.bib", "missing.txt"]
        var originals: [AttachmentRecord] = []
        for (index, name) in names.enumerated() {
            let folder = directory.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            let file = folder.appendingPathComponent(name)
            try Data("Contents \(index)".utf8).write(to: file)
            try await originals.append(source.attachFile(at: file, to: entry.id))
        }
        let missing = try #require(originals.last)
        try await FileManager.default.removeItem(at: source.attachmentFile(for: entry.id, attachmentID: missing.id))

        let archive = directory.appendingPathComponent("Reading List.aar")
        #expect(try await source.exportBibliographyArchive(.scope(.collection(child.id)), to: archive) == [missing])
        await #expect(throws: LibraryError.self) {
            try await source.exportBibliographyArchive(.scope(.library), to: archive)
        }
        let input = try DirectoryBibliographyImport(contentsOf: archive)
        let root = Set(try FileManager.default.contentsOfDirectory(atPath: input.directory.path))
        #expect(root == ["manifest.json", "Example", "example (2)"])
        let folder = input.directory.appendingPathComponent("Example")
        let exportedNames = Set(try FileManager.default.contentsOfDirectory(atPath: folder.path))
        #expect(exportedNames == ["Example.bib", "Example (2).bib", "paper.pdf", "paper (2).pdf", "paper (3).pdf"])

        let imported = try await target.importDirectoryBibliography(input)
        #expect(imported.map(\.metadata) == [entry.metadata, sameFolderName.metadata])
        let importedEntry = try #require(imported.first)
        #expect(importedEntry.id != entry.id)
        let attachments = try await target.attachments(for: importedEntry.id)
        #expect(attachments.map(\.originalFilename) == names)
        #expect(Set(attachments.map(\.id)).isDisjoint(with: originals.map(\.id)))
        for (index, attachment) in attachments.dropLast().enumerated() {
            let url = try await target.attachmentFile(for: importedEntry.id, attachmentID: attachment.id)
            #expect(try Data(contentsOf: url) == Data("Contents \(index)".utf8))
        }
        #expect(input.missingAttachmentNames() == ["missing.txt"])
        let collections = try await target.collections()
        let importedParent = try #require(collections.first { $0.name == parent.name })
        let importedChild = try #require(collections.first { $0.name == child.name })
        #expect(collections.count == 2)
        #expect(importedChild.parentID == importedParent.id)
        #expect(try await target.memberships(for: importedEntry.id).map(\.collectionID) == [importedChild.id])
    }
}

@Test func extractedBibliographyRejectsUnsupportedVersionsAndRollsBackMissingCopies() async throws {
    try await withTemporaryLibrary { library, directory in
        let root = directory.appendingPathComponent("Extracted", isDirectory: true)
        let folder = root.appendingPathComponent("Example", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let manifest = root.appendingPathComponent("manifest.json")
        try Data(#"{"format":"tinyrefs-export","schema_version":2}"#.utf8).write(to: manifest)
        #expect(throws: (any Error).self) { try DirectoryBibliographyImport(contentsOf: root) }

        let manifestText = """
        {
          "format": "tinyrefs-export", "schema_version": 1,
          "references": [{
            "bib": "Example/Example.bib", "collection_ids": ["reading-list"],
            "attachments": [
              {"file": "first.txt", "original_filename": "paper.txt"},
              {"file": "second.txt", "original_filename": "paper.txt"}
            ]
          }],
          "collections": [{"id": "reading-list", "name": "Reading List", "parent_id": null}]
        }
        """
        try Data(manifestText.utf8).write(to: manifest)
        try Data("@book{Example,title={Example}}".utf8).write(to: folder.appendingPathComponent("Example.bib"))
        let first = folder.appendingPathComponent("first.txt")
        let second = folder.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try manager.createSymbolicLink(at: second, withDestinationURL: first)
        #expect(throws: (any Error).self) { try DirectoryBibliographyImport(contentsOf: root) }
        try manager.removeItem(at: second)
        try Data("second".utf8).write(to: second)
        let input = try DirectoryBibliographyImport(contentsOf: root)
        try manager.removeItem(at: second)
        await #expect(throws: (any Error).self) { try await library.importDirectoryBibliography(input) }
        #expect(try await library.references(in: .library).isEmpty)
        #expect(try await library.collections().isEmpty)
        #expect(try manager.contentsOfDirectory(atPath: directory.appendingPathComponent("attachments").path).isEmpty)

        let original = try await library.createReference(.init(
            citationKey: "Example", entryType: "article", fields: ["title": "{Existing}"]
        ))
        let attachment = try await library.attachFile(at: first, to: original.id)
        let managed = try await library.attachmentFile(for: original.id, attachmentID: attachment.id)
        await #expect(throws: (any Error).self) {
            try await library.importDirectoryBibliography(input, overwriting: [0: original], replacingAttachments: [0])
        }
        #expect(try await library.references(in: .library) == [original])
        #expect(try await library.collections().isEmpty)
        #expect(try await library.attachments(for: original.id) == [attachment])
        #expect(try Data(contentsOf: managed) == Data("first".utf8))
        #expect(try manager.contentsOfDirectory(atPath: directory.appendingPathComponent("attachments").path).count == 1)
    }
}
