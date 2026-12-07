import Foundation
import Observation
import TinyRefs

@MainActor @Observable
final class BibliographyImport: Identifiable {
    struct Entry: Sendable {
        let source: String
        let number: Int
        var metadata: ReferenceMetadata
    }

    struct Group: Identifiable {
        let key: String
        let existing: ReferenceRow?
        let indices: [Int]
        var id: Int { indices[0] }
    }

    let collectionID: UUID?
    let entries: [Entry]
    let archive: DirectoryBibliographyImport?
    private(set) var groups: [Group] = []
    private(set) var previews: [Int: StructuredBibliographyFields] = [:]
    private var occupied: Set<Data> = []
    var keys: [Int: String] = [:]
    var skipped: Set<Int> = []
    var error: String?

    init(entries: [Entry], collectionID: UUID?, archive: DirectoryBibliographyImport? = nil) {
        self.entries = entries
        self.collectionID = collectionID
        self.archive = archive
    }

    var importCount: Int { entries.count - skipped.count }

    func key(at index: Int) -> String { keys[index] ?? entries[index].metadata.citationKey }

    var issues: [Int: String] {
        let active = entries.indices.filter { !skipped.contains($0) }
        let reviewable = Set(groups.flatMap(\.indices))
        let grouped = Dictionary(grouping: active, by: { Data(key(at: $0).utf8) })
        var issues: [Int: String] = [:]
        // A concurrent collision on a key outside the sheet is picked up by the transactional retry.
        for (key, indices) in grouped {
            if occupied.contains(key) {
                for index in indices where reviewable.contains(index) {
                    issues[index] = "This citation key is already in use."
                }
            } else if indices.count > 1 {
                for index in indices where reviewable.contains(index) {
                    issues[index] = "Another incoming entry uses this citation key."
                }
            }
        }
        for (index, key) in keys where !skipped.contains(index) && issues[index] == nil {
            do {
                _ = try BibLaTeX.serialize(ReferenceMetadata(citationKey: key, entryType: "misc"))
            } catch {
                issues[index] = "Enter a valid citation key."
            }
        }
        return issues
    }

    func submittedEntries(at indices: [Int]) -> [ReferenceMetadata] {
        indices.map { index in
            var metadata = entries[index].metadata
            metadata.citationKey = key(at: index)
            return metadata
        }
    }

    func submit(at indices: [Int], in store: any LibraryStore) async throws -> [String] {
        if let archive {
            guard let library = store as? SQLiteLibrary else { throw WindowError.libraryUnavailable }
            let accessed = archive.directory.startAccessingSecurityScopedResource()
            defer { if accessed { archive.directory.stopAccessingSecurityScopedResource() } }
            try await library.importDirectoryBibliography(archive, into: collectionID, skipping: skipped, citationKeys: keys)
            return archive.missingAttachmentNames(skipping: skipped)
        }
        try await store.importReferences(submittedEntries(at: indices), into: collectionID)
        return []
    }

    func review(_ conflicts: BibliographyImportConflicts, submitted: [Int], in store: any LibraryStore) async throws {
        let occupiedKeys = try await store.citationKeys()
        var groups: [Group] = []
        var previews = self.previews
        for conflict in conflicts.conflicts {
            let indices = conflict.incomingIndices.map { submitted[$0] }
            let existing = try conflict.existing.map {
                ReferenceRow($0, try BibLaTeX.structuredFields(for: $0.metadata))
            }
            for index in indices where previews[index] == nil {
                previews[index] = try BibLaTeX.structuredFields(for: entries[index].metadata)
            }
            groups.append(Group(key: conflict.citationKey, existing: existing, indices: indices))
        }
        occupied = Set(occupiedKeys.map { Data($0.utf8) })
        var reserved = occupied.union(submitted.map { Data(key(at: $0).utf8) })
        for group in groups {
            // One entry may use the original key when the collision is entirely within the import.
            let needsKey = group.existing == nil ? group.indices.dropFirst() : group.indices[...]
            for index in needsKey where keys[index] == nil {
                var suffix = 2
                var key = "\(group.key)-\(suffix)"
                while !reserved.insert(Data(key.utf8)).inserted {
                    suffix += 1
                    key = "\(group.key)-\(suffix)"
                }
                keys[index] = key
            }
        }
        self.previews = previews
        // Keep prior groups reviewable if a concurrent import adds a collision on retry.
        let newIndices = Set(groups.flatMap(\.indices))
        self.groups = self.groups.compactMap { group in
            let remaining = group.indices.filter { !newIndices.contains($0) }
            return remaining.isEmpty ? nil : Group(key: group.key, existing: group.existing, indices: remaining)
        } + groups
    }
}

extension LibraryWindowModel {
    func importBibliographies(_ urls: [URL], into collectionID: UUID?) {
        guard bibliographyImport == nil, !urls.isEmpty else { return }
        run { store in
            let (entries, archive) = try await Task.detached(priority: .userInitiated) {
                let archiveURL = urls.first { url in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    return DirectoryBibliographyImport.matches(url)
                }
                if let url = archiveURL {
                    guard urls.count == 1 else { throw WindowError.mixedBibliographyImport }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let archive = try DirectoryBibliographyImport(contentsOf: url)
                    let entries = archive.references.enumerated().map { offset, metadata in
                        BibliographyImport.Entry(source: url.lastPathComponent, number: offset + 1, metadata: metadata)
                    }
                    return (entries, Optional(archive))
                }
                let entries = try urls.flatMap { url in
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    let candidates = try BibLaTeX.importCandidates(from: Data(contentsOf: url))
                    return candidates.enumerated().map { offset, metadata in
                        BibliographyImport.Entry(source: url.lastPathComponent, number: offset + 1, metadata: metadata)
                    }
                }
                return (entries, nil)
            }.value
            try await self.startBibliographyImport(.init(entries: entries, collectionID: collectionID, archive: archive), in: store)
        }
    }

    private func startBibliographyImport(_ draft: BibliographyImport, in store: any LibraryStore) async throws {
        let indices = Array(draft.entries.indices)
        do {
            showMissingImportedAttachments(try await draft.submit(at: indices, in: store))
        } catch let conflicts as BibliographyImportConflicts {
            try await draft.review(conflicts, submitted: indices, in: store)
            bibliographyImport = draft
        }
    }

    func finishBibliographyImport(_ draft: BibliographyImport) async {
        guard bibliographyImport === draft, !working, draft.issues.isEmpty else { return }
        if draft.importCount == 0 {
            bibliographyImport = nil
            return
        }
        draft.error = nil
        do {
            try await perform { store in
                let indices = draft.entries.indices.filter { !draft.skipped.contains($0) }
                do {
                    let missing = try await draft.submit(at: indices, in: store)
                    bibliographyImport = nil
                    showMissingImportedAttachments(missing)
                } catch let conflicts as BibliographyImportConflicts {
                    try await draft.review(conflicts, submitted: indices, in: store)
                    draft.error = "The library changed during review. Check the updated conflicts."
                }
            }
        } catch {
            draft.error = error.localizedDescription
        }
    }

    private func showMissingImportedAttachments(_ names: [String]) {
        guard !names.isEmpty else { return }
        let filenames = names.sorted().joined(separator: "\n")
        notice = WindowNotice(title: "Archive Import Complete",
                              message: "These attachment files were already missing from the export:\n\(filenames)")
    }
}
