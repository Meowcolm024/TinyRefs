import AppKit
import Foundation
import OSLog
import SwiftUI
import TinyRefs
import UniformTypeIdentifiers

enum LibraryEditor: Identifiable {
    case newReference(prefilledBibTeX: String = "")
    case editReference(BibliographicReference)
    case newCollection(UUID?)
    case renameCollection(LibraryCollection)
    case moveCollection(LibraryCollection)
    case reassign(AttachmentRecord)

    var id: String {
        switch self {
        case .newReference: "reference-new"
        case .editReference(let reference): "reference-\(reference.id.uuidString)"
        case .newCollection: "new-collection"
        case .renameCollection(let collection): "rename-\(collection.id)"
        case .moveCollection(let collection): "move-\(collection.id)"
        case .reassign(let attachment): "reassign-\(attachment.id)"
        }
    }
}

enum LibraryConfirmation {
    case deleteCollection(LibraryCollection)
    case removeReferences([BibliographicReference], from: LibraryCollection)
    case unfileReferences(ids: [UUID], subject: String)
    case trashReferences(ids: [UUID], subject: String)
    case detach(AttachmentRecord)
    case purge(BibliographicReference)
    case openLink(URL)

    var isDestructive: Bool {
        if case .openLink = self { return false }
        return true
    }

    var title: String {
        switch self {
        case .deleteCollection: "Delete Collection?"
        case .removeReferences: "Remove from Collection?"
        case .unfileReferences: "Remove from All Collections?"
        case .trashReferences: "Move to Trash?"
        case .detach: "Remove Attachment?"
        case .purge: "Move to macOS Trash?"
        case .openLink: "Open Link?"
        }
    }
    var action: String {
        switch self {
        case .deleteCollection: "Delete Collection"
        case .removeReferences: "Remove from Collection"
        case .unfileReferences: "Remove from All Collections"
        case .trashReferences: "Move to Trash"
        case .detach: "Remove Attachment"
        case .purge: "Move to macOS Trash"
        case .openLink: "Open Link"
        }
    }
    var detail: String {
        switch self {
        case .deleteCollection(let collection):
            "“\(collection.name)” and its memberships will be removed. Its child collections will move to the top level."
        case .removeReferences(let references, let collection):
            "\(Self.subject(count: references.count, citationKey: references.first?.metadata.citationKey)) will be removed from “\(collection.name)” and will stay in your library."
        case .unfileReferences(_, let subject):
            "\(subject) will be removed from all collections and will appear in Unfiled Items."
        case .trashReferences(_, let subject):
            "\(subject) will move to the library Trash. You can restore the selection from Trash."
        case .detach(let attachment):
            "The managed copy of “\(attachment.originalFilename)” will be removed."
        case .purge(let reference):
            "A recovery folder for “\(reference.metadata.citationKey)” will be sent to macOS Trash."
        case .openLink(let url):
            url.absoluteString
        }
    }

    static func trashReferences(_ references: [BibliographicReference]) -> Self {
        .trashReferences(ids: references.map(\.id),
                         subject: subject(count: references.count, citationKey: references.first?.metadata.citationKey))
    }

    static func subject(count: Int, citationKey: String?) -> String {
        if count == 1 {
            if let citationKey { return "“\(citationKey)”" }
            return "The reference"
        }
        return "\(count) references"
    }
}

enum LibraryFilePicker: Equatable {
    case importBibliography(ReferenceScope)
    case attach(UUID)

    var types: [UTType] {
        switch self {
        case .importBibliography:
            [BibliographyExportFormat.bibTeX.contentType, BibliographyExportFormat.archive.contentType, .folder]
        case .attach: [.item]
        }
    }
}

enum BibliographyExportFormat: String, CaseIterable, Sendable {
    case bibTeX = "BibTeX"
    case json = "JSON"
    case archive = "Apple Archive"

    var fileExtension: String {
        switch self {
        case .bibTeX: "bib"
        case .json: "json"
        case .archive: "aar"
        }
    }

    var contentType: UTType {
        switch self {
        case .bibTeX: UTType(filenameExtension: fileExtension) ?? .plainText
        case .json: .json
        case .archive: UTType(filenameExtension: fileExtension, conformingTo: .archive) ?? .archive
        }
    }
}

enum BibliographyExportSource: Equatable, Sendable {
    case library
    case unfiled
    case collection(LibraryCollection)
    case selection([BibliographicReference])

    var title: String {
        switch self {
        case .library: "Library"
        case .unfiled: "Unfiled Items"
        case .collection(let collection): collection.name
        case .selection: "Selected References"
        }
    }

    var archiveSelection: BibliographyExportSelection {
        switch self {
        case .library: .scope(.library)
        case .unfiled: .scope(.unfiled)
        case .collection(let collection): .scope(.collection(collection.id))
        case .selection(let references): .references(references.map(\.id))
        }
    }

    func filename(for format: BibliographyExportFormat = .bibTeX) -> String {
        if case .selection = self { return "References.\(format.fileExtension)" }
        let name = title.components(separatedBy: CharacterSet(charactersIn: "/:")).joined(separator: "-")
        return "\(name).\(format.fileExtension)"
    }
}

extension LibraryWindowModel {
    var defaultBibliographyExportSource: BibliographyExportSource {
        if let selectedCollection { return .collection(selectedCollection) }
        return tableScope == .unfiled ? .unfiled : .library
    }

    func backupLibrary(to destination: URL) async {
        guard canBackUpLibrary, let library = store as? SQLiteLibrary else { return }
        working = true
        defer { working = false }

        do {
            let parent = destination.deletingLastPathComponent()
            let accessed = parent.startAccessingSecurityScopedResource()
            defer { if accessed { parent.stopAccessingSecurityScopedResource() } }
            let missing = try await library.backup(to: destination)
            var message = "Saved to \(destination.path)."
            if !missing.isEmpty {
                let filenames = missing.map(\.originalFilename).sorted().joined(separator: "\n")
                message += "\n\nAttachment files already missing from the library\n\(filenames)"
            }
            notice = WindowNotice(title: "Library Backup Complete", message: message)
        } catch { report(error) }
    }

    func exportBibliography(
        _ source: BibliographyExportSource, format: BibliographyExportFormat = .bibTeX, to destination: URL
    ) async {
        guard canExportBibliography, let store else { return }
        working = true
        defer { working = false }

        do {
            let accessURL = format == .archive ? destination.deletingLastPathComponent() : destination
            let accessed = accessURL.startAccessingSecurityScopedResource()
            defer { if accessed { accessURL.stopAccessingSecurityScopedResource() } }
            if format == .archive {
                guard let library = store as? SQLiteLibrary else { throw WindowError.libraryUnavailable }
                let missing = try await library.exportBibliographyArchive(source.archiveSelection, to: destination)
                showMissingExportAttachments(missing, destination: destination)
                return
            }
            try await Task.detached {
                let references: [BibliographicReference]
                switch source {
                case .library:
                    references = try await store.references(in: .library, matching: nil)
                case .unfiled:
                    references = try await store.references(in: .unfiled, matching: nil)
                case .collection(let collection):
                    references = try await store.references(in: .collection(collection.id), matching: nil)
                case .selection(let selection):
                    references = selection
                }
                let metadata = references.map(\.metadata)
                let text = try format == .json ? BibLaTeX.structuredJSON(for: metadata) : BibLaTeX.serialize(metadata)
                try Data(text.utf8).write(to: destination, options: .atomic)
            }.value
        } catch { report(error) }
    }

    private func showMissingExportAttachments(_ missing: [AttachmentRecord], destination: URL) {
        guard !missing.isEmpty else { return }
        let filenames = missing.map(\.originalFilename).sorted().joined(separator: "\n")
        notice = WindowNotice(title: "Archive Export Complete",
                              message: "Saved to \(destination.path).\n\nMissing attachment files\n\(filenames)")
    }

    func importFromClipboard(_ pasteboard: NSPasteboard = .general) {
        guard canImportFromClipboard else { return }
        guard let text = pasteboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            report(WindowError.emptyBibliographyClipboard)
            return
        }
        editor = .newReference(prefilledBibTeX: text)
    }

    func createReference(fromBibTeX source: String) async throws {
        let reference = try await perform { store in
            let entries = try await Task.detached {
                try BibLaTeX.references(from: Data(source.utf8))
            }.value
            guard entries.count == 1, let metadata = entries.first else { throw WindowError.expectedSingleReference }
            return try await store.createReference(metadata)
        }
        revealCreatedReference(reference)
    }

    func createReference(_ metadata: ReferenceMetadata) async throws {
        let reference = try await perform { try await $0.createReference(metadata) }
        revealCreatedReference(reference)
    }

    private func revealCreatedReference(_ reference: BibliographicReference) {
        selectScope(.unfiled)
        tableSelection = [reference.id]
        tableSearch = ""
        showsInspector = true
    }

    func save(_ metadata: ReferenceMetadata, replacing original: BibliographicReference) async throws {
        let old = original.metadata
        let changes = ReferenceChanges(
            citationKey: old.citationKey == metadata.citationKey ? nil : metadata.citationKey,
            entryType: old.entryType == metadata.entryType ? nil : metadata.entryType,
            fields: metadata.fields.filter { old.fields[$0.key] != $0.value },
            removedFields: old.fields.keys.filter { metadata.fields[$0] == nil }
        )
        _ = try await perform { try await $0.updateReference(id: original.id, changes: changes) }
    }

    func requestDeletionOfSelectedReferences(moveToTrash: Bool) -> Bool {
        if tableScope == .trash {
            guard moveToTrash, let reference = selectedReference, reference.trashedAt != nil else { return false }
            return requestConfirmation(.purge(reference))
        }
        let references = selectedReferences
        guard !references.isEmpty else { return false }
        if moveToTrash {
            return requestConfirmation(.trashReferences(references))
        }
        guard let collection = selectedCollection else { return false }
        return requestConfirmation(.removeReferences(references, from: collection))
    }

    @discardableResult
    func requestConfirmation(_ choice: LibraryConfirmation) -> Bool {
        guard !working, confirmation == nil else { return false }
        confirmation = choice
        return true
    }

    func restore(_ reference: BibliographicReference) {
        run { [self] store in
            try await store.restoreReference(id: reference.id)
            clearSelection(for: reference.id)
        }
    }

    func confirm(_ confirmation: LibraryConfirmation) {
        switch confirmation {
        case .deleteCollection(let collection):
            run { try await $0.deleteCollection(id: collection.id) }
        case .removeReferences(let references, let collection):
            let ids = references.map(\.id)
            run { [self] store in
                try await store.removeReferences(ids, from: collection.id)
                if tableScope == .collection(collection.id) { tableSelection.subtract(ids) }
            }
        case .unfileReferences(let ids, _):
            run { [self] store in
                try await store.removeReferencesFromAllCollections(ids)
                if tableScope.collectionID != nil { tableSelection.subtract(ids) }
            }
        case .trashReferences(let ids, _):
            run { [self] store in
                try await store.moveReferencesToTrash(ids: ids)
                tableSelection.subtract(ids)
            }
        case .detach(let attachment):
            run { try await $0.detachAttachment(id: attachment.id) }
        case .purge(let reference):
            run { [self] store in
                let result = try await store.purgeReference(id: reference.id)
                clearSelection(for: reference.id)
                if !result.missingAttachments.isEmpty {
                    notice = WindowNotice(
                        title: "Recovery Folder Sent to Trash",
                        message: "Missing attachments\n" + result.missingAttachments.map(\.originalFilename).joined(separator: "\n")
                    )
                }
            }
        case .openLink(let url):
            if !NSWorkspace.shared.open(url) { report(WindowError.cannotOpen(url.absoluteString)) }
        }
    }

    func addReferences(_ referenceIDs: [UUID], to collectionID: UUID) {
        run { try await $0.addReferences(referenceIDs, to: collectionID) }
    }

    func moveCollection(id: UUID, to parentID: UUID?) async throws {
        try await perform { try await $0.moveCollection(id: id, to: parentID) }
        if let parentID { setExpanded(true, collectionID: parentID) }
    }

    func dropCollection(_ item: CollectionDrag, into parentID: UUID?) -> Bool {
        guard !working, item.libraryDirectory == libraryDirectory,
              let collection = collections.first(where: { $0.id == item.collectionID }),
              collection.parentID != parentID else { return false }
        if let parentID, !canParentCollection(collection.id, under: parentID) { return false }

        Task {
            do { try await moveCollection(id: item.collectionID, to: parentID) } catch { report(error) }
        }
        return true
    }

    func dropInSidebar(_ items: [CollectionDrop], in scope: ReferenceScope) -> Bool {
        guard !working, !items.isEmpty else { return false }
        let collectionID = scope.collectionID
        if items.count == 1, case .collection(let item) = items[0] {
            guard scope == .library || collectionID != nil else { return false }
            return dropCollection(item, into: collectionID)
        }

        let referenceDrags = items.compactMap { item -> ReferenceDrag? in
            if case .reference(let drag) = item, drag.libraryDirectory == libraryDirectory { return drag }
            return nil
        }
        if referenceDrags.count == items.count, let first = referenceDrags.first {
            guard referenceDrags.allSatisfy({ $0.isTrashed == first.isTrashed && !$0.referenceIDs.isEmpty }) else {
                return false
            }
            let referenceIDs = Array(Set(referenceDrags.flatMap(\.referenceIDs)))
            if scope == .unfiled || scope == .trash {
                guard !first.isTrashed, store != nil else { return false }
                let key = referenceIDs.count == 1 ? tableRows.first(where: { $0.id == referenceIDs[0] })?.key : nil
                let subject = LibraryConfirmation.subject(count: referenceIDs.count, citationKey: key)
                return requestConfirmation(scope == .unfiled
                    ? .unfileReferences(ids: referenceIDs, subject: subject)
                    : .trashReferences(ids: referenceIDs, subject: subject))
            }
            if first.isTrashed {
                run { [self] store in
                    try await store.restoreReferences(ids: referenceIDs, into: collectionID)
                    if tableScope == .trash { tableSelection.subtract(referenceIDs) }
                }
                return true
            }
            guard let collectionID else { return false }
            addReferences(referenceIDs, to: collectionID)
            return true
        }

        let urls = items.compactMap { item -> URL? in
            if case .bibliography(let url) = item { return url }
            return nil
        }
        return urls.count == items.count && dropBibliographies(urls, in: scope)
    }

    func handleFiles(_ urls: [URL], for picker: LibraryFilePicker) {
        if case .importBibliography(let scope) = picker {
            importBibliographies(urls, into: scope.collectionID)
            return
        }
        guard case .attach(let id) = picker else { return }
        run { store in
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                try await store.attachFile(at: url, to: id)
            }
        }
    }

    func dropBibliographies(_ urls: [URL], in scope: ReferenceScope) -> Bool {
        guard !working, bibliographyImport == nil, scope.allowsImport, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else {
            return false
        }
        guard urls.allSatisfy({ $0.pathExtension.lowercased() == "bib" })
            || (urls.count == 1 && urls.contains(where: DirectoryBibliographyImport.matches)) else { return false }
        handleFiles(urls, for: .importBibliography(scope))
        return true
    }

    func dropFiles(_ urls: [URL], on reference: BibliographicReference) -> Bool {
        guard !working, reference.trashedAt == nil, !urls.isEmpty, urls.allSatisfy(\.isFileURL) else { return false }
        handleFiles(urls, for: .attach(reference.id))
        return true
    }

    func dropOnReferenceRow(_ urls: [URL], reference: BibliographicReference) -> Bool {
        if urls.contains(where: DirectoryBibliographyImport.matches) {
            return dropBibliographies(urls, in: tableScope)
        }
        return dropFiles(urls, on: reference)
    }

    func quickLookAttachment(for request: DetailsRequest) async throws -> URL? {
        guard request == detailsRequest, let id = request.id, let store else { return nil }
        return try await firstAvailableAttachment(for: id, in: store)
    }

    func moveAttachment(_ attachment: AttachmentRecord, direction: AttachmentMoveDirection) {
        run { try await $0.moveAttachment(id: attachment.id, direction: direction) }
    }

    func openAttachment(_ attachment: AttachmentRecord) {
        guard let store else { return }
        Task {
            do {
                let url = try await store.attachmentFile(for: attachment.referenceID, attachmentID: attachment.id)
                if attachment.isPDF {
                    try await openInPreview(url)
                } else if !NSWorkspace.shared.open(url) {
                    throw WindowError.cannotOpen(attachment.originalFilename)
                }
            } catch { report(error) }
        }
    }

    func showAttachmentInFinder(_ attachment: AttachmentRecord) {
        guard let store else { return }
        Task {
            do {
                let url = try await store.attachmentFile(for: attachment.referenceID, attachmentID: attachment.id)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { report(error) }
        }
    }

    func openPreferredAttachment(for reference: BibliographicReference, showInspectorIfUnavailable: Bool = false) {
        guard let store else { return }
        Task {
            do {
                guard let url = try await firstAvailableAttachment(for: reference.id, in: store) else {
                    if showInspectorIfUnavailable {
                        showsInspector = true
                        return
                    }
                    throw LibraryError.noAvailableAttachments(reference.id)
                }
                guard NSWorkspace.shared.open(url) else { throw WindowError.cannotOpen(url.lastPathComponent) }
            } catch {
                showsInspector = true
                report(error)
            }
        }
    }

    func refreshAttachmentAvailability(for id: UUID) async {
        guard let store else { return }
        let requestedRevision = revision
        let available: Bool
        do {
            available = try await firstAvailableAttachment(for: id, in: store) != nil
        } catch {
            guard !Task.isCancelled, requestedRevision == revision else { return }
            Logger(subsystem: "org.tinyrefs.app", category: "Attachments")
                .debug("Could not check attachment availability: \(error.localizedDescription)")
            available = false
        }
        guard !Task.isCancelled, requestedRevision == revision else { return }
        if available { openableReferences.insert(id) } else { openableReferences.remove(id) }
    }

    func copyCitationKey(_ reference: BibliographicReference) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(reference.metadata.citationKey, forType: .string)
    }

    func copyBibliography(_ references: [BibliographicReference], to pasteboard: NSPasteboard = .general) {
        guard !references.isEmpty else { return }
        do {
            let text = try BibLaTeX.serialize(references.map(\.metadata))
            pasteboard.clearContents()
            guard pasteboard.setString(text, forType: .string) else { throw WindowError.cannotCopyBibliography }
        } catch { report(error) }
    }

    private func clearSelection(for id: UUID) {
        tableSelection.remove(id)
    }
}

extension AttachmentRecord {
    var isPDF: Bool { URL(fileURLWithPath: originalFilename).pathExtension.lowercased() == "pdf" }
}

@MainActor
private func firstAvailableAttachment(for referenceID: UUID, in store: any LibraryStore) async throws -> URL? {
    do {
        return try await store.attachmentFile(for: referenceID, attachmentID: nil)
    } catch LibraryError.noAvailableAttachments {
        return nil
    }
}

@MainActor
private func openInPreview(_ url: URL) async throws {
    guard let preview = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Preview") else {
        throw WindowError.cannotOpen(url.lastPathComponent)
    }
    _ = try await NSWorkspace.shared.open([url], withApplicationAt: preview, configuration: .init())
}
