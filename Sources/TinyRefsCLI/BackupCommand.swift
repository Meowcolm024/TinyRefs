import ArgumentParser
import Foundation

extension TinyRefsCommand {
    struct Backup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Back up the library database and available attachments to a new directory."
        )

        @OptionGroup var databaseOptions: DatabaseOptions
        @Argument(help: "An unused directory path outside the source library.", completion: .directory)
        var destination: String

        func validate() throws {
            guard !destination.isEmpty else { throw ValidationError("Specify a backup destination directory.") }
        }

        func run() async throws {
            let library = try databaseOptions.openLibrary(requireExisting: true)
            let folder = URL(fileURLWithPath: (destination as NSString).expandingTildeInPath, isDirectory: true)
            let missing = try await library.backup(to: folder)
            try warnAboutMissingAttachments(missing)
            print(folder.path)
        }
    }
}
