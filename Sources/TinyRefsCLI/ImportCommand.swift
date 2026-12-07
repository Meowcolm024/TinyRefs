import ArgumentParser
import Foundation
import TinyRefs

struct ImportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "import",
        abstract: "Import BibLaTeX, JSON, or a TinyRefs archive into the library."
    )

    @OptionGroup var databaseOptions: DatabaseOptions
    @Argument(help: "The bibliography file, Apple Archive, or extracted export directory. Use '-' for stdin.",
              completion: .file(extensions: ["bib", "json", "aar"]))
    var file: String
    @Option(help: "Add imported references to this collection.")
    var collection: String?
    @Flag(help: "Read reference metadata in the format produced by export --json.")
    var json = false
    @Flag(help: "Print the parsed references as JSON without opening or modifying the library.")
    var preview = false

    func validate() throws {
        if preview, collection != nil {
            throw ValidationError("Choose either --preview or --collection.")
        }
    }

    func run() async throws {
        if file != "-" {
            let folder = URL(fileURLWithPath: (file as NSString).expandingTildeInPath, isDirectory: true)
            if DirectoryBibliographyImport.matches(folder) {
                try await importDirectory(at: folder)
                return
            }
        }
        let data = try readCLIInput(from: file)
        if preview, !json {
            print(try BibLaTeX.importJSON(from: data))
            return
        }

        let entries = try json ? JSONDecoder().decode([ReferenceMetadata].self, from: data)
            : BibLaTeX.importCandidates(from: data)
        if preview {
            _ = try BibLaTeX.serialize(entries)
            print(try BibLaTeX.structuredJSON(for: entries))
            return
        }

        let library = try databaseOptions.openLibrary()
        let imported = try await library.importReferences(entries, into: resolveCollection(in: library))
        for reference in imported {
            print(displayID(reference.id))
        }
    }

    private func importDirectory(at folder: URL) async throws {
        guard !json else { throw ValidationError("Omit --json when importing an archive or export directory.") }
        let source = try DirectoryBibliographyImport(contentsOf: folder)
        if preview {
            print(try BibLaTeX.structuredJSON(for: source.references))
            return
        }
        let library = try databaseOptions.openLibrary()
        let imported = try await library.importDirectoryBibliography(source, into: resolveCollection(in: library))
        for name in source.missingAttachmentNames() {
            let message = "Warning: Attachment '\(name)' was already missing from the export.\n"
            try FileHandle.standardError.write(contentsOf: Data(message.utf8))
        }
        for reference in imported { print(displayID(reference.id)) }
    }

    private func resolveCollection(in library: SQLiteLibrary) async throws -> UUID? {
        guard let collection else { return nil }
        return try await requireCollection(named: collection, in: library).id
    }
}
