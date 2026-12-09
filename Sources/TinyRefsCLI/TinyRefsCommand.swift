import ArgumentParser
import Foundation
import TinyRefs

@main
struct TinyRefsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "tinyrefs",
        abstract: "Manage a TinyRefs reference library.",
        subcommands: [
            ImportCommand.self, ExportCommand.self, Query.self, Show.self, Key.self, Create.self, Edit.self,
            CollectionCommand.self, Attach.self, Detach.self, Reassign.self, Reorder.self, Open.self,
            Trash.self, Restore.self, Purge.self, Backup.self,
        ]
    )

    @OptionGroup var databaseOptions: DatabaseOptions
}

struct DatabaseOptions: ParsableArguments {
    @Option(help: ArgumentHelp(
        "Library directory containing library.sqlite and attachments/. Defaults to ~/Library/Application Support/TinyRefs.",
        valueName: "directory"
    ))
    var database: String?

    func validate() throws {
        if database?.isEmpty == true {
            throw ValidationError("--database requires a library directory.")
        }
    }

    func openLibrary(requireExisting: Bool = false) throws -> SQLiteLibrary {
        let directory = database.map {
            URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath, isDirectory: true)
        } ?? SQLiteLibrary.defaultDirectoryURL
        if requireExisting { return try SQLiteLibrary(existingAt: directory) }
        return try SQLiteLibrary(directory: directory)
    }
}

struct ReferenceArgument: ParsableArguments {
    @Argument(help: "The reference UUID.", transform: parseReferenceID)
    var uuid: UUID

    func fetch(from reader: any ReferenceReader) async throws -> BibliographicReference {
        guard let reference = try await reader.reference(id: uuid) else {
            throw LibraryError.referenceNotFound(uuid)
        }
        return reference
    }
}

func parseReferenceID(_ value: String) throws -> UUID {
    guard let id = UUID(uuidString: value) else { throw ValidationError("Expected a reference UUID.") }
    return id
}

func readCLIInput(from path: String) throws -> Data {
    if path == "-" { return try FileHandle.standardInput.readToEnd() ?? Data() }
    return try Data(contentsOf: URL(fileURLWithPath: path))
}

struct ReferenceIDInput: ParsableArguments {
    @Option(help: "Read one reference UUID per line from a file. Use '-' for stdin.")
    var idsFrom: String?

    func read() throws -> [UUID]? {
        guard let idsFrom else { return nil }
        guard let text = String(data: try readCLIInput(from: idsFrom), encoding: .utf8) else {
            throw CLIError.invalidReferenceIDListEncoding
        }
        var seen: Set<UUID> = []
        var ids: [UUID] = []
        for (offset, line) in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.isEmpty { continue }
            guard let id = UUID(uuidString: value) else { throw CLIError.invalidReferenceIDOnLine(offset + 1) }
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids
    }
}

func requireCollection(named name: String, in store: any CollectionStore) async throws -> LibraryCollection {
    let collections = try await store.collections()
    guard let match = collections.first(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
        throw CLIError.unknownCollection(name)
    }
    return match
}

enum CLIError: LocalizedError {
    case unknownCollection(String)
    case invalidReferenceIDListEncoding
    case invalidReferenceIDOnLine(Int)

    var errorDescription: String? {
        switch self {
        case .unknownCollection(let name):
            "Collection '\(name)' was not found."
        case .invalidReferenceIDListEncoding:
            "The reference ID list must be UTF-8."
        case .invalidReferenceIDOnLine(let line):
            "Expected a reference UUID on line \(line) of the ID list."
        }
    }
}

func encodeJSON(_ value: some Encodable) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    encoder.keyEncodingStrategy = .convertToSnakeCase
    encoder.dateEncodingStrategy = .iso8601
    return try encoder.encode(value)
}

func printJSON(_ value: some Encodable) throws {
    print(String(decoding: try encodeJSON(value), as: UTF8.self))
}

func displayID(_ id: UUID) -> String {
    id.uuidString.lowercased()
}
