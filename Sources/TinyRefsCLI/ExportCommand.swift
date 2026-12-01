import ArgumentParser
import Foundation
import TinyRefs

struct ExportCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "export",
        abstract: "Export active references as BibLaTeX or JSON."
    )

    @OptionGroup var databaseOptions: DatabaseOptions
    @OptionGroup var idInput: ReferenceIDInput
    @Argument(help: "The destination file. Omit or use '-' for stdout.",
              completion: .file(extensions: ["bib", "json"]))
    var file: String?
    @Option(help: "Export active references in this collection.")
    var collection: String?
    @Flag(help: "Export the shared reference metadata as JSON.")
    var json = false

    func validate() throws {
        if collection != nil, idInput.idsFrom != nil {
            throw ValidationError("Choose either --collection or --ids-from.")
        }
    }

    func run() async throws {
        let ids = try idInput.read()
        let library = try databaseOptions.openLibrary()
        let destination = file.flatMap { $0 == "-" ? nil : URL(fileURLWithPath: $0) }
        if let destination { try validateDestination(destination, in: library) }

        let references: [BibliographicReference]
        if let ids {
            references = try await library.activeReferences(ids: ids)
        } else if let collection {
            let selected = try await requireCollection(named: collection, in: library)
            references = try await library.references(in: .collection(selected.id))
        } else {
            references = try await library.references(in: .library)
        }
        let metadata = references.map(\.metadata)
        let text = try json ? BibLaTeX.structuredJSON(for: metadata) : BibLaTeX.serialize(metadata)
        if let destination {
            try Data(text.utf8).write(to: destination, options: .atomic)
        } else {
            print(text, terminator: json ? "\n" : "")
        }
    }

    private func validateDestination(_ destination: URL, in library: SQLiteLibrary) throws {
        let databasePath = library.databaseURL.resolvingSymlinksInPath().path
        let destinationPath = destination.resolvingSymlinksInPath().path
        let databaseFiles = ["", "-journal", "-wal", "-shm"].map { databasePath + $0 }
        guard !databaseFiles.contains(where: { $0.caseInsensitiveCompare(destinationPath) == .orderedSame }) else {
            throw ValidationError("Choose a destination other than the library database files.")
        }
    }
}
