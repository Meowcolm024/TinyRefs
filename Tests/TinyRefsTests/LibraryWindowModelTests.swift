import AppKit
import CoreTransferable
import Foundation
import Testing
import UniformTypeIdentifiers
import TinyRefs
@testable import TinyRefsApp

@Test @MainActor func inspectorShowsDuplicateMetadataOnceAndKeepsDistinctValues() throws {
    var metadata = ReferenceMetadata(citationKey: "Example", entryType: "article", fields: [
        "title": "{Example}", "author": "{Doe, Jane}", "keywords": "{logic, types}",
        "date": "{2025-04-12}", "year": "{2025}", "month": "{April}", "day": "12",
        "journaltitle": "{Journal of Logic}", "journal": "{Journal of Logic}",
        "location": "{London}", "address": "{London}", "booktitle": "{Proceedings}",
        "doi": "{10.1234/example}", "url": "{https://dx.doi.org/10.1234/example}",
        "isbn": "{978-1-23456-789-0}", "pages": "{12--18}", "custom_note": "{Keep this}",
    ])
    let parsed = try BibLaTeX.structuredFields(for: metadata)
    let row = ReferenceRow(.init(id: UUID(), metadata: metadata), parsed)
    let fields = ReferenceInspector.plainFields(for: row)
    #expect(fields.map(\.key) == ["journaltitle", "booktitle", "pages", "location", "isbn", "custom_note"])
    #expect(fields.first?.label == "Published In")
    #expect(fields.first(where: { $0.key == "pages" })?.value == "12–18")
    #expect(ReferenceInspector.additionalURL(in: parsed) == nil)

    metadata.fields["journal"] = "{Another Journal}"
    metadata.fields["address"] = "{Oxford}"
    metadata.fields["year"] = "{2024}"
    metadata.fields["month"] = "{May}"
    metadata.fields["url"] = "{https://example.org/article}"
    let distinct = try BibLaTeX.structuredFields(for: metadata)
    let distinctRow = ReferenceRow(.init(id: row.id, metadata: metadata), distinct)
    #expect(ReferenceInspector.plainFields(for: distinctRow).map(\.key) == [
        "journaltitle", "journal", "booktitle", "pages", "address", "location", "isbn", "custom_note", "month", "year",
    ])
    #expect(ReferenceInspector.additionalURL(in: distinct) == "https://example.org/article")
}

@Test func quickLookResolvesAnAvailableAttachmentForTheCurrentSelection() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let reference = try await library.createReference(.init(citationKey: "SystemT", entryType: "book"))
        let model = LibraryWindowModel(store: library)
        model.tableSelection = [reference.id]
        let request = model.detailsRequest
        #expect(try await model.quickLookAttachment(for: request) == nil)

        let missingSource = directory.appendingPathComponent("A.txt")
        let availableSource = directory.appendingPathComponent("B.txt")
        try Data("A".utf8).write(to: missingSource)
        try Data("B".utf8).write(to: availableSource)
        let missing = try await library.attachFile(at: missingSource, to: reference.id)
        let available = try await library.attachFile(at: availableSource, to: reference.id)
        let missingURL = try await library.attachmentFile(for: reference.id, attachmentID: missing.id)
        let availableURL = try await library.attachmentFile(for: reference.id, attachmentID: available.id)
        #expect(try await model.quickLookAttachment(for: request) == missingURL)

        model.moveAttachment(missing, direction: .down)
        try await waitForRevision(1, in: model)
        #expect(try await model.quickLookAttachment(for: request) == nil)
        let currentRequest = model.detailsRequest
        #expect(try await model.quickLookAttachment(for: currentRequest) == availableURL)
        try FileManager.default.removeItem(at: availableURL)
        #expect(try await model.quickLookAttachment(for: currentRequest) == missingURL)
        model.tableSelection = []
        #expect(try await model.quickLookAttachment(for: currentRequest) == nil)
    }
}

@Test func openingAnotherLibraryInPlacePreservesTheCurrentLibraryUntilItSucceeds() async throws {
    try await withTemporaryLibrary { @MainActor first, directory in
        let firstCollection = try await first.createCollection(named: "First")
        let firstReference = try await first.createReference(.init(citationKey: "First", entryType: "book"))
        try await first.setMembership(.init(collectionID: firstCollection.id, referenceID: firstReference.id), isMember: true)
        let secondDirectory = directory.appendingPathComponent("Second", isDirectory: true)
        let second = try SQLiteLibrary.create(at: secondDirectory)
        let secondReference = try await second.createReference(.init(citationKey: "Second", entryType: "book"))

        let model = LibraryWindowModel()
        await model.openLibrary(at: first.databaseURL)
        await model.loadCollections()
        model.selectScope(.collection(firstCollection.id))
        model.tableSearch = "First"
        model.tableSelection = [firstReference.id]
        model.setExpanded(true, collectionID: firstCollection.id)
        await model.loadTable(model.tableQuery)
        await model.loadDetails(model.detailsRequest)
        model.openableReferences = [firstReference.id]
        let firstRevision = model.revision

        await model.openLibrary(at: directory.appendingPathComponent("Missing"))
        #expect(model.notice != nil)
        #expect(model.selectedReference == firstReference)
        #expect(model.tableScope == .collection(firstCollection.id))
        #expect(model.revision == firstRevision)

        model.notice = nil
        await model.openLibrary(at: secondDirectory)
        #expect(model.libraryDirectory?.path == secondDirectory.resolvingSymlinksInPath().path)
        #expect(model.tableScope == .library)
        #expect(model.tableSearch.isEmpty && model.tableSelection.isEmpty && model.collections.isEmpty)
        #expect(model.tableRows.isEmpty)
        #expect(model.expandedCollections.isEmpty)
        #expect(model.details == nil)
        #expect(model.openableReferences.isEmpty)
        #expect(model.revision == firstRevision + 1)
        await model.loadTable(model.tableQuery)
        #expect(model.tableRows.map(\.reference) == [secondReference])
    }
}

@Test func openingAtStartupReportsFailureThenCreatesTheRequestedLibrary() async throws {
    try await withTemporaryLibrary { @MainActor _, directory in
        let model = LibraryWindowModel()
        let destination = directory.appendingPathComponent("New", isDirectory: true)

        await model.openLibrary(at: destination)
        #expect(model.store == nil)
        #expect(model.startupError != nil)
        #expect(model.notice == nil)
        #expect(!model.opening && !model.working)
        #expect(model.revision == 0)

        model.editor = .newReference()
        await model.openLibrary(at: destination, createIfMissing: true)
        #expect(model.store == nil)
        #expect(model.startupError != nil)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        model.editor = nil

        await model.openLibrary(at: destination, createIfMissing: true)
        #expect(model.libraryDirectory?.path == destination.resolvingSymlinksInPath().path)
        #expect(model.startupError == nil)
        #expect(!model.opening && !model.working)
        #expect(model.revision == 1)
        let created = try SQLiteLibrary(existingAt: destination)
        #expect(try await created.references(in: .library).isEmpty)
    }
}

@Test func cancellingAnOpenKeepsTheCurrentLibrary() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let model = LibraryWindowModel()
        await model.openLibrary(at: library.databaseURL)
        let originalDirectory = try #require(model.libraryDirectory)
        let revision = model.revision
        let destination = directory.appendingPathComponent("Other", isDirectory: true)
        _ = try SQLiteLibrary.create(at: destination)

        let opening = Task { await model.openLibrary(at: destination) }
        opening.cancel()
        await opening.value

        #expect((model.store as? SQLiteLibrary)?.databaseURL == library.databaseURL)
        #expect(model.libraryDirectory == originalDirectory)
        #expect(model.notice == nil && model.startupError == nil)
        #expect(!model.opening && !model.working)
        #expect(model.revision == revision)
    }
}

@Test func libraryCommandsRespectBusyAndPresentationState() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let model = LibraryWindowModel()
        #expect(model.canOpenLibrary)
        #expect(!model.canExportBibliography)
        do {
            try await model.perform { _ in }
            Issue.record("Expected the library to be unavailable")
        } catch WindowError.libraryUnavailable {}
        #expect(model.revision == 0)

        model.store = library
        #expect(model.canExportBibliography)
        model.confirmation = .openLink(URL(fileURLWithPath: "/"))
        #expect(!model.canOpenLibrary)
        model.confirmation = nil
        model.filePicker = .importBibliography(.library)
        #expect(!model.canOpenLibrary && !model.canExportBibliography)
        let destination = directory.appendingPathComponent("Blocked.bib")
        await model.exportBibliography(.library, to: destination)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        model.filePicker = nil
        #expect(model.canExportBibliography)
        model.showBibliographyExporter()
        let options = try #require(model.bibliographyExportOptions)
        #expect(options.sources == [.library, .unfiled])
        #expect(!model.canOpenLibrary && !model.canExportBibliography)
        await model.exportBibliography(.library, to: destination)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        model.bibliographyExportOptions = nil

        let reference = try await model.perform { store in
            #expect(model.working)
            #expect(!model.canOpenLibrary && !model.canExportBibliography)
            do {
                try await model.perform { _ in }
                Issue.record("Expected the library to be busy")
            } catch WindowError.libraryBusy {}
            #expect(model.revision == 0)
            return try await store.createReference(.init(citationKey: "Example", entryType: "book"))
        }
        #expect(try await library.reference(id: reference.id) == reference)
        #expect(!model.working)
        #expect(model.revision == 1)
    }
}

@Test func bibliographyFileImportCapturesTheCurrentScopeAndKeepsThePendingRequest() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let model = LibraryWindowModel()
        model.requestBibliographyFileImport()
        #expect(model.filePicker == nil)

        model.store = library
        model.selectScope(.trash)
        model.requestBibliographyFileImport()
        #expect(model.filePicker == nil)

        let collection = try await library.createCollection(named: "Reading")
        model.selectScope(.collection(collection.id))
        model.working = true
        model.requestBibliographyFileImport()
        #expect(model.filePicker == nil)

        model.working = false
        #expect(model.canImportBibliographyFromFile)
        model.requestBibliographyFileImport()
        #expect(model.filePicker == .importBibliography(.collection(collection.id)))
        #expect(!model.canImportBibliographyFromFile)

        model.selectScope(.library)
        model.requestBibliographyFileImport()
        #expect(model.filePicker == .importBibliography(.collection(collection.id)))
        model.filePicker = nil
        model.requestBibliographyFileImport()
        #expect(model.filePicker == .importBibliography(.library))
    }
}

@Test func clipboardImportPrefillsNewReferenceWithoutSavingIt() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let model = LibraryWindowModel(store: library)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        try #require(pasteboard.setString(" \n", forType: .string))
        model.importFromClipboard(pasteboard)
        #expect(model.editor == nil)
        #expect(model.notice?.message == "The clipboard has no text to import.")
        model.notice = nil

        let text = "  @book{Clipboard, title={Review before saving}}\n"
        pasteboard.clearContents()
        try #require(pasteboard.setString(text, forType: .string))
        model.importFromClipboard(pasteboard)
        guard case .newReference(let source) = model.editor else {
            Issue.record("Expected a new reference draft from the clipboard.")
            return
        }
        #expect(source == text)
        #expect(try await library.references(in: .library).isEmpty)

        try await model.createReference(fromBibTeX: source)
        #expect(try await library.references(in: .unfiled).map(\.metadata.citationKey) == ["Clipboard"])
    }
}

@Test(arguments: ["", "@book{First,} @book{Second,}"])
func creatingFromBibTeXRequiresExactlyOneEntry(source: String) async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let model = LibraryWindowModel(store: library)
        do {
            try await model.createReference(fromBibTeX: source)
            Issue.record("Expected the model to reject zero or multiple BibTeX entries")
        } catch WindowError.expectedSingleReference {}
        #expect(try await library.references(in: .library).isEmpty)
        #expect(model.tableScope == .library)
        #expect(model.tableSelection.isEmpty)
        #expect(model.revision == 1)
        #expect(!model.working)
    }
}

@Test func loadingDetailsUsesTheLatestMetadataMembershipsAndAttachments() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let original = try await library.createReference(.init(citationKey: "Original", entryType: "book", fields: [
            "title": "{Original title}", "note": "{Remove}", "publisher": "{Example Press}",
        ]))
        let collection = try await library.createCollection(named: "Reading")
        try await library.setMembership(.init(collectionID: collection.id, referenceID: original.id), isMember: true)
        let source = directory.appendingPathComponent("notes.txt")
        try Data("Notes".utf8).write(to: source)
        let attachment = try await library.attachFile(at: source, to: original.id)

        let model = LibraryWindowModel(store: library)
        await model.loadTable(model.tableQuery)
        model.tableSelection = [original.id]
        let previousRequest = model.detailsRequest
        await model.loadDetails(previousRequest)
        #expect(model.details?.reference == original)
        #expect(model.details?.collectionIDs == [collection.id])
        #expect(model.details?.attachments == [attachment])

        let edited = ReferenceMetadata(citationKey: "Edited", entryType: "article", fields: [
            "title": "{Edited title}", "publisher": "{Example Press}", "custom": "{Added}",
        ])
        try await model.save(edited, replacing: original)
        let currentRequest = model.detailsRequest
        #expect(currentRequest.revision == previousRequest.revision + 1)
        await model.loadDetails(previousRequest)
        #expect(model.details?.reference == original)
        await model.loadDetails(currentRequest)
        #expect(model.tableRows.first?.reference == original)
        #expect(model.selectedReference?.id == original.id)
        #expect(model.selectedReference?.metadata == edited)
        #expect(model.selectedRow?.title == "Edited title")

        model.tableSelection = [UUID()]
        await model.loadDetails(model.detailsRequest)
        #expect(model.details == nil)
        #expect(model.selectedReference == nil)
        model.tableSelection = [original.id]
        await model.loadDetails(model.detailsRequest)
        try #require(model.details != nil)
        model.tableSelection = []
        await model.loadDetails(model.detailsRequest)
        #expect(model.details == nil)
    }
}

@Test func staleAndCancelledTableLoadsLeaveTheCurrentResultsInPlace() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let active = try await library.createReference(.init(citationKey: "Active", entryType: "book"))
        let trashed = try await library.createReference(.init(citationKey: "Trashed", entryType: "book"))
        try await library.moveReferenceToTrash(id: trashed.id)
        let model = LibraryWindowModel(store: library)
        let oldQuery = model.tableQuery
        model.selectScope(.trash)
        await model.loadTable(model.tableQuery)
        #expect(model.hasCurrentTableResults)
        model.tableSelection = [trashed.id]

        model.selectScope(.trash)
        await model.loadTable(oldQuery)
        #expect(model.tableRows.map(\.id) == [trashed.id])
        #expect(model.tableSelection == [trashed.id])

        model.tableSearch = active.metadata.citationKey
        let query = model.tableQuery
        let loading = Task { await model.loadTable(query) }
        loading.cancel()
        await loading.value
        #expect(!model.hasCurrentTableResults)
        #expect(model.tableRows.map(\.id) == [trashed.id])
        #expect(model.tableSelection == [trashed.id])
        #expect(model.notice == nil)
    }
}

@Test func broadeningSearchKeepsTheQueryAndRanksExactMatchesFirst() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let identifier = "10.1234/example"
        let earlier = try await library.createReference(.init(
            citationKey: "Earlier", entryType: "article",
            fields: ["title": "{Alpha}", "note": "{\(identifier)plus ExactKeyPlus}"]
        ))
        let exact = try await library.createReference(.init(
            citationKey: "ExactKey", entryType: "article", fields: ["title": "{Zeta}", "doi": "{\(identifier)}"]
        ))
        let collection = try await library.createCollection(named: "Empty", parentID: nil)
        let model = LibraryWindowModel(store: library)
        model.selectScope(.collection(collection.id))
        model.tableSearch = "  10.1234/EXAMPLE  "
        await model.loadTable(model.tableQuery)
        #expect(model.hasCurrentTableResults && model.tableRows.isEmpty)

        model.selectScope(.library)
        #expect(model.tableSearch == "  10.1234/EXAMPLE  ")
        #expect(!model.hasCurrentTableResults)
        await model.loadTable(model.tableQuery)
        #expect(model.hasCurrentTableResults)
        #expect(model.sortedTableRows.map(\.id) == [exact.id, earlier.id])

        model.tableSearch = "exactkey"
        await model.loadTable(model.tableQuery)
        #expect(model.sortedTableRows.map(\.id) == [exact.id, earlier.id])

        model.tableSort = [KeyPathComparator(\ReferenceRow.title, comparator: .localizedStandard)]
        #expect(model.sortedTableRows.map(\.id) == [earlier.id, exact.id])
    }
}

@Test func deletingTheSelectedCollectionReturnsToTheLibrary() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let parent = try await library.createCollection(named: "Parent")
        let child = try await library.createCollection(named: "Child", parentID: parent.id)
        let reference = try await library.createReference(.init(citationKey: "Example", entryType: "book"))
        try await library.setMembership(.init(collectionID: parent.id, referenceID: reference.id), isMember: true)
        let model = LibraryWindowModel(store: library)
        await model.loadCollections()
        model.setExpanded(true, collectionID: parent.id)
        model.setExpanded(false, collectionID: parent.id)
        #expect(model.expandedCollections.isEmpty)
        model.selectScope(.collection(parent.id))
        await model.loadTable(model.tableQuery)
        model.tableSelection = [reference.id]
        try #require(model.selectedReference == reference)

        model.confirm(.deleteCollection(parent))
        try await waitForRevision(1, in: model)
        await model.loadCollections()
        #expect(model.tableScope == .library)
        #expect(model.selectedCollection == nil)
        #expect(model.tableRows.isEmpty && model.tableSelection.isEmpty)
        #expect(model.collectionTree.map(\.id) == [child.id])
        #expect(model.title(for: model.tableScope) == "Library")
        #expect(model.title(for: .collection(child.id)) == child.name)
        #expect(model.title(for: .collection(parent.id)) == "Collection")
        #expect(try await library.reference(id: reference.id) == reference)
    }
}

@Test func movingCollectionsPreservesTheirContentsAndRejectsInvalidDrops() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let source = try await library.createCollection(named: "Source")
        let child = try await library.createCollection(named: "Child", parentID: source.id)
        let target = try await library.createCollection(named: "Target")
        let reference = try await library.createReference(.init(citationKey: "SystemT", entryType: "book"))
        let membership = CollectionMembership(collectionID: source.id, referenceID: reference.id)
        try await library.setMembership(membership, isMember: true)

        let model = LibraryWindowModel(store: library)
        await model.loadCollections()
        model.selectScope(.collection(source.id))
        let drag = CollectionDrag(collectionID: source.id)
        let foreignDrag = CollectionDrag(collectionID: source.id, libraryDirectory: URL(fileURLWithPath: "/Other"))
        #expect(!model.dropCollection(drag, into: source.id))
        #expect(!model.dropCollection(drag, into: child.id))
        #expect(!model.dropCollection(drag, into: nil))
        #expect(!model.dropCollection(drag, into: UUID()))
        #expect(!model.dropCollection(foreignDrag, into: target.id))

        let data = try await drag.exported(as: CollectionDrag.contentType)
        let drop = try await CollectionDrop(importing: data, contentType: CollectionDrag.contentType)
        try #require(model.dropInSidebar([drop], in: .collection(target.id)))
        try await waitForRevision(1, in: model)
        await model.loadCollections()
        #expect(model.expandedCollections.contains(target.id))
        #expect(model.tableScope == .collection(source.id))
        #expect(model.collectionTree.first?.children.first?.id == source.id)
        #expect(!model.dropCollection(drag, into: target.id))

        try await model.moveCollection(id: source.id, to: nil)
        await model.loadCollections()
        #expect(model.collectionTree.first?.id == source.id)
        #expect(model.collectionTree.first?.children.map(\.id) == [child.id])
        #expect(try await library.memberships(for: reference.id) == [membership])
    }
}

@Test func droppingReferencesAddsMembershipsAndRejectsForeignOrMixedItems() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let destination = try await library.createCollection(named: "Reading")
        let first = try await library.createReference(.init(citationKey: "First", entryType: "book"))
        let second = try await library.createReference(.init(citationKey: "Second", entryType: "book"))
        let firstItem = CollectionDrop.reference(ReferenceDrag(referenceIDs: [first.id]))
        let secondItem = CollectionDrop.reference(ReferenceDrag(referenceIDs: [second.id]))
        let foreignItem = CollectionDrop.reference(ReferenceDrag(referenceIDs: [second.id], libraryDirectory: directory))
        let model = LibraryWindowModel(store: library)

        #expect(!model.dropInSidebar([], in: .collection(destination.id)))
        #expect(!model.dropInSidebar([firstItem], in: .library))
        #expect(!model.dropInSidebar([firstItem, foreignItem], in: .collection(destination.id)))
        let bibliography = directory.appendingPathComponent("References.bib")
        #expect(!model.dropInSidebar([firstItem, .bibliography(bibliography)], in: .collection(destination.id)))

        try #require(model.dropInSidebar([firstItem, secondItem], in: .collection(destination.id)))
        try await waitForRevision(1, in: model)
        #expect(try await library.references(in: .collection(destination.id)) == [first, second])

        try #require(model.requestConfirmation(.removeReferences([first], from: destination)))
        let removal = try #require(model.confirmation)
        #expect(removal.detail.contains("Reading"))
        #expect(try await library.references(in: .collection(destination.id)) == [first, second])
        model.confirm(removal)
        try await waitForRevision(2, in: model)
        #expect(try await library.references(in: .collection(destination.id)) == [second])
    }
}

@Test(arguments: [false, true])
func referenceDragCarriesTheInternalPayloadForCollectionDrops(isTrashed: Bool) async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let created = try await library.createReference(.init(citationKey: "Example", entryType: "article", fields: ["title": "{Café}"]))
        if isTrashed { try await library.moveReferenceToTrash(id: created.id) }
        let collection = try await library.createCollection(named: "Reading")
        let model = LibraryWindowModel()
        await model.openLibrary(at: library.databaseURL)
        if isTrashed { model.selectScope(.trash) }
        let libraryDirectory = try #require(model.libraryDirectory)
        let drag = ReferenceRowDrag(
            internalDrag: ReferenceDrag(referenceIDs: [created.id], isTrashed: isTrashed, libraryDirectory: libraryDirectory),
            metadata: created.metadata
        )
        let provider = try drag.itemProvider()
        #expect(provider.registeredTypeIdentifiers == [UTType.fileURL.identifier, UTType.utf8PlainText.identifier])
        let file: URL = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: URL.self) { continuation.resume(with: $0) }
        }
        #expect(file.isFileURL)
        #expect(file.lastPathComponent == "Example.bib")
        let contents = try String(contentsOf: file, encoding: .utf8)
        #expect(contents == (try BibLaTeX.serialize(created.metadata)))
        let text: String = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: String.self) { continuation.resume(with: $0) }
        }
        #expect(text == contents)
        let finderCopy = directory.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: finderCopy)
        let copiedDrop = try await CollectionDrop(importing: finderCopy.dataRepresentation, contentType: .fileURL)
        #expect(CollectionDrop.fileURLs(in: [copiedDrop]) == [finderCopy])
        let drop: CollectionDrop = try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadTransferable(type: CollectionDrop.self) { continuation.resume(with: $0) }
        }
        #expect(CollectionDrop.fileURLs(in: [drop]) == nil)
        let revision = model.revision
        try #require(model.dropInSidebar([drop], in: .collection(collection.id)))
        try await waitForRevision(revision + 1, in: model)
        #expect(try await library.references(in: .collection(collection.id)) == [created])
    }
}

@Test(arguments: [ReferenceScope.unfiled, .trash])
func droppingActiveReferencesOnUnfiledOrTrashWaitsForConfirmation(destination: ReferenceScope) async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let first = try await library.createReference(.init(citationKey: "First", entryType: "book"))
        let second = try await library.createReference(.init(citationKey: "Second", entryType: "book"))
        let other = try await library.createReference(.init(citationKey: "Other", entryType: "book"))
        let ids = [first.id, second.id]
        let source = try await library.createCollection(named: "Source")
        let another = try await library.createCollection(named: "Another")
        try await library.addReferences(ids + [other.id], to: source.id)
        try await library.addReferences(ids, to: another.id)
        let file = directory.appendingPathComponent("Notes.txt")
        let contents = Data("Keep this attachment".utf8)
        try contents.write(to: file)
        let attachment = try await library.attachFile(at: file, to: first.id)
        let managed = try await library.attachmentFile(for: first.id, attachmentID: attachment.id)

        let model = LibraryWindowModel(store: library)
        model.selectScope(.collection(source.id))
        model.tableSelection = [first.id, second.id, other.id]
        let drag = CollectionDrop.reference(ReferenceDrag(referenceIDs: ids))
        let trashDrag = CollectionDrop.reference(ReferenceDrag(referenceIDs: ids, isTrashed: true))
        let foreignDrag = CollectionDrop.reference(ReferenceDrag(referenceIDs: ids, libraryDirectory: directory))
        #expect(!model.dropInSidebar([trashDrag], in: destination))
        #expect(!model.dropInSidebar([foreignDrag], in: destination))
        #expect(!model.dropInSidebar([.collection(CollectionDrag(collectionID: source.id))], in: destination))

        try #require(model.dropInSidebar([drag], in: destination))
        let expectedTitle = destination == .trash ? "Move to Trash?" : "Remove from All Collections?"
        #expect(model.confirmation?.title == expectedTitle)
        #expect(model.confirmation?.detail.contains("2 references") == true)
        #expect(!model.dropInSidebar([drag], in: destination))
        #expect(try await library.references(in: destination).isEmpty)
        model.confirmation = nil
        #expect(try await library.references(in: .collection(source.id)) == [first, other, second])
        #expect(try await library.references(in: .collection(another.id)) == [first, second])
        #expect(model.revision == 0)

        try #require(model.dropInSidebar([drag], in: destination))
        model.confirm(try #require(model.confirmation))
        model.confirmation = nil
        try await waitForRevision(1, in: model)
        #expect(try await library.references(in: destination).map(\.id) == ids)
        #expect(try await library.references(in: .collection(source.id)) == [other])
        #expect(model.tableSelection == [other.id])
        #expect(try await library.attachments(for: first.id) == [attachment])
        #expect(try Data(contentsOf: managed) == contents)
        let expectedCollections: Set<UUID> = destination == .trash ? [source.id, another.id] : []
        for id in ids {
            #expect(Set(try await library.memberships(for: id).map(\.collectionID)) == expectedCollections)
        }
    }
}

@Test func droppingTrashedReferencesRestoresThemAndPreservesMemberships() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let first = try await library.createReference(.init(citationKey: "First", entryType: "book"))
        let second = try await library.createReference(.init(citationKey: "Second", entryType: "book"))
        let original = try await library.createCollection(named: "Original")
        let destination = try await library.createCollection(named: "Reading")
        let ids = [first.id, second.id]
        try await library.addReferences([first.id], to: original.id)
        try await library.moveReferencesToTrash(ids: ids)

        let model = LibraryWindowModel(store: library)
        model.selectScope(.trash)
        model.tableSelection = Set(ids)
        let firstItem = CollectionDrop.reference(ReferenceDrag(referenceIDs: [first.id], isTrashed: true))
        let secondItem = CollectionDrop.reference(ReferenceDrag(referenceIDs: [second.id], isTrashed: true))
        let foreignItem = CollectionDrop.reference(ReferenceDrag(
            referenceIDs: [second.id], isTrashed: true, libraryDirectory: directory
        ))
        #expect(!model.dropInSidebar([firstItem, foreignItem], in: .collection(destination.id)))

        try #require(model.dropInSidebar([firstItem], in: .library))
        try await waitForRevision(1, in: model)
        #expect(model.tableSelection == [second.id])
        #expect(try await library.references(in: .collection(original.id)) == [first])
        #expect(try await library.references(in: .collection(destination.id)).isEmpty)

        try await library.moveReferenceToTrash(id: first.id)
        let batch = CollectionDrop.reference(ReferenceDrag(referenceIDs: ids, isTrashed: true))
        try #require(model.dropInSidebar([batch, secondItem], in: .collection(destination.id)))
        try await waitForRevision(2, in: model)
        #expect(model.tableSelection.isEmpty)
        #expect(try await library.references(in: .trash).isEmpty)
        #expect(try await library.references(in: .collection(original.id)) == [first])
        #expect(try await library.references(in: .collection(destination.id)) == [first, second])
    }
}

@Test func droppingBibliographiesImportsIntoTheDestinationAndReportsFailures() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let collection = try await library.createCollection(named: "Reading")
        let model = LibraryWindowModel(store: library)
        let fixture = try #require(Bundle.module.url(
            forResource: "Scala", withExtension: "bib", subdirectory: "Fixtures"
        ))
        let source = directory.appendingPathComponent("Scala.BIB")
        try FileManager.default.copyItem(at: fixture, to: source)
        let wrongExtension = directory.appendingPathComponent("Notes.txt")
        let remote = try #require(URL(string: "https://example.org/References.bib"))
        #expect(!model.dropBibliographies([], in: .library))
        #expect(!model.dropBibliographies([source], in: .trash))
        #expect(!model.dropBibliographies([source, wrongExtension], in: .library))
        #expect(!model.dropBibliographies([remote], in: .library))

        try #require(model.dropInSidebar([.bibliography(source)], in: .collection(collection.id)))
        try await waitForRevision(1, in: model)
        #expect(model.notice == nil)
        model.selectScope(.collection(collection.id))
        await model.loadTable(model.tableQuery)
        let imported = model.tableRows.map(\.reference)
        #expect(imported.map(\.metadata.citationKey) == ["Amin2016", "Hu2019", "Odersky2016", "Rapoport2019"])

        let hu = try #require(imported.first { $0.metadata.citationKey == "Hu2019" })
        #expect(hu.metadata.fields["issue_date"] == "{January 2020}")
        #expect(hu.metadata.fields["articleno"] == "{9}")
        model.tableSelection = [hu.id]
        await model.loadDetails(model.detailsRequest)
        let details = try #require(model.details)
        #expect(details.collectionIDs == [collection.id])
        #expect(details.row.structured.authors.last?.displayName == "Ondřej Lhoták")
        #expect(details.row.structured.date?.text == "2019-12")
        #expect(ReferenceInspector.additionalURL(in: details.row.structured) == nil)

        let amin = try #require(model.tableRows.first { $0.key == "Amin2016" })
        let container = try #require(ReferenceInspector.plainFields(for: amin).first { $0.key == "booktitle" })
        #expect(container.label == "Published In")
        #expect(container.value == "A List of Successes That Can Change the World: Essays Dedicated to Philip Wadler on the Occasion of His 60th Birthday")

        let missing = directory.appendingPathComponent("Missing.bib")
        try #require(model.dropBibliographies([missing], in: .library))
        try await waitForRevision(2, in: model)
        #expect(model.notice?.title == "TinyRefs")
        #expect(try await library.references(in: .library) == imported)
    }
}

@Test func droppingFilesTracksAvailableAttachmentsAndDetachingRemovesTheManagedCopy() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let reference = try await library.createReference(.init(citationKey: "Example", entryType: "book"))
        let model = LibraryWindowModel(store: library)
        let notes = directory.appendingPathComponent("Notes.txt")
        let pdf = directory.appendingPathComponent("Paper.PDF")
        try Data("Notes".utf8).write(to: notes)
        try Data("%PDF-1.4".utf8).write(to: pdf)
        let remote = try #require(URL(string: "https://example.org/Paper.pdf"))
        #expect(!model.dropFiles([], on: reference))
        #expect(!model.dropFiles([remote], on: reference))

        try #require(model.dropFiles([notes], on: reference))
        try await waitForRevision(1, in: model)
        await model.refreshAttachmentAvailability(for: reference.id)
        #expect(model.openableReferences == [reference.id])

        try #require(model.dropOnReferenceRow([pdf], reference: reference))
        try await waitForRevision(2, in: model)
        await model.refreshAttachmentAvailability(for: reference.id)
        #expect(model.openableReferences == [reference.id])
        let attachments = try await library.attachments(for: reference.id)
        let pdfAttachment = try #require(attachments.first(where: { $0.originalFilename == "Paper.PDF" }))
        let notesAttachment = try #require(attachments.first(where: { $0.originalFilename == "Notes.txt" }))
        let managedPDF = try await library.attachmentFile(for: reference.id, attachmentID: pdfAttachment.id)
        try FileManager.default.removeItem(at: managedPDF)
        await model.refreshAttachmentAvailability(for: reference.id)
        #expect(model.openableReferences == [reference.id])
        #expect(model.notice == nil)

        let managedNotes = try await library.attachmentFile(for: reference.id, attachmentID: notesAttachment.id)
        model.confirm(.detach(notesAttachment))
        try await waitForRevision(3, in: model)
        await model.refreshAttachmentAvailability(for: reference.id)
        #expect(model.openableReferences.isEmpty)
        #expect(try await library.attachments(for: reference.id) == [pdfAttachment])
        #expect(!FileManager.default.fileExists(atPath: managedNotes.path))
        #expect(FileManager.default.fileExists(atPath: notes.path))
    }
}

@Test func bibliographyDropsCanAttachToAReferenceOrImportIntoACollection() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let collection = try await library.createCollection(named: "Reading")
        let reference = try await library.createReference(.init(citationKey: "Existing", entryType: "book"))
        try await library.setMembership(.init(collectionID: collection.id, referenceID: reference.id), isMember: true)
        let source = directory.appendingPathComponent("New.BIB")
        try Data("@book{Imported, title = {New reference}}".utf8).write(to: source)
        let model = LibraryWindowModel(store: library)
        model.selectScope(.collection(collection.id))

        try #require(model.dropOnReferenceRow([source], reference: reference))
        try await waitForRevision(1, in: model)
        #expect(try await library.references(in: model.tableScope) == [reference])
        let attachments = try await library.attachments(for: reference.id)
        #expect(attachments.map(\.originalFilename) == ["New.BIB"])

        try #require(model.dropBibliographies([source], in: model.tableScope))
        try await waitForRevision(2, in: model)
        await model.loadTable(model.tableQuery)
        #expect(model.tableRows.map(\.key) == ["Existing", "Imported"])
        #expect(try await library.attachments(for: reference.id) == attachments)
    }
}

@Test(arguments: [false, true])
func openingAnUnavailableAttachmentUsesTheRequestedFallback(showInspectorIfUnavailable: Bool) async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let reference = try await library.createReference(.init(citationKey: "Example", entryType: "book"))
        let source = directory.appendingPathComponent("Missing.txt")
        try Data("Unavailable".utf8).write(to: source)
        let attachment = try await library.attachFile(at: source, to: reference.id)
        let managed = try await library.attachmentFile(for: reference.id, attachmentID: attachment.id)
        try FileManager.default.removeItem(at: managed)

        let model = LibraryWindowModel(store: library)
        model.showsInspector = false
        model.openPreferredAttachment(for: reference, showInspectorIfUnavailable: showInspectorIfUnavailable)

        if showInspectorIfUnavailable {
            try await waitForWindowState { model.showsInspector }
            #expect(model.notice == nil)
        } else {
            try await waitForWindowState { model.notice != nil }
            #expect(model.showsInspector)
            #expect(model.notice?.message == LibraryError.noAvailableAttachments(reference.id).localizedDescription)
        }
    }
}

@Test func deletingSelectedReferencesWaitsForConfirmationAndPreservesOtherMemberships() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let first = try await library.createReference(.init(citationKey: "First", entryType: "book"))
        let second = try await library.createReference(.init(citationKey: "Second", entryType: "book"))
        let source = try await library.createCollection(named: "Source")
        let other = try await library.createCollection(named: "Other")
        let ids = [first.id, second.id]
        try await library.addReferences(ids, to: source.id)
        try await library.addReferences(ids, to: other.id)
        let model = LibraryWindowModel(store: library)

        await model.loadCollections()
        await model.loadTable(model.tableQuery)
        model.tableSelection = Set(ids)
        #expect(!model.requestDeletionOfSelectedReferences(moveToTrash: false))

        model.selectScope(.collection(source.id))
        await model.loadTable(model.tableQuery)
        model.tableSelection = Set(ids)
        try #require(model.requestDeletionOfSelectedReferences(moveToTrash: false))
        #expect(model.confirmation?.title == "Remove from Collection?")
        #expect(!model.requestDeletionOfSelectedReferences(moveToTrash: true))
        model.confirmation = nil
        #expect(try await library.references(in: .collection(source.id)) == [first, second])
        #expect(model.tableSelection == Set(ids))

        try #require(model.requestDeletionOfSelectedReferences(moveToTrash: false))
        let removal = try #require(model.confirmation)
        model.tableSelection = [second.id]
        model.confirm(removal)
        model.confirmation = nil
        try await waitForRevision(1, in: model)
        #expect(model.tableSelection.isEmpty)
        #expect(try await library.references(in: .collection(source.id)).isEmpty)
        #expect(try await library.references(in: .collection(other.id)) == [first, second])
        #expect(try await library.references(in: .trash).isEmpty)

        model.selectScope(.collection(other.id))
        await model.loadTable(model.tableQuery)
        model.tableSelection = Set(ids)
        try #require(model.requestDeletionOfSelectedReferences(moveToTrash: true))
        #expect(model.confirmation?.title == "Move to Trash?")
        model.confirmation = nil
        #expect(try await library.references(in: .trash).isEmpty)
        #expect(model.tableSelection == Set(ids))

        try #require(model.requestDeletionOfSelectedReferences(moveToTrash: true))
        model.confirm(try #require(model.confirmation))
        model.confirmation = nil
        try await waitForRevision(2, in: model)
        #expect(model.tableSelection.isEmpty)
        #expect(try await library.references(in: .trash).map(\.id) == ids)
        #expect(try await library.memberships(for: first.id).map(\.collectionID) == [other.id])

        model.selectScope(.trash)
        await model.loadTable(model.tableQuery)
        model.tableSelection = Set(ids)
        #expect(!model.requestDeletionOfSelectedReferences(moveToTrash: false))
        #expect(!model.requestDeletionOfSelectedReferences(moveToTrash: true))
        model.tableSelection = [first.id]
        #expect(!model.requestDeletionOfSelectedReferences(moveToTrash: false))
        try #require(model.requestDeletionOfSelectedReferences(moveToTrash: true))
        guard case .purge(let reference) = model.confirmation else {
            Issue.record("Expected confirmation before sending a reference to macOS Trash.")
            return
        }
        #expect(reference.id == first.id)
        model.confirmation = nil
        #expect(try await library.references(in: .trash).map(\.id) == ids)
    }
}

@Test func trashingAndRestoringAReferenceClearsOnlyItsSelection() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let reference = try await library.createReference(.init(citationKey: "Example", entryType: "book"))
        let other = try await library.createReference(.init(citationKey: "Other", entryType: "book"))
        let model = LibraryWindowModel(store: library)
        model.tableSelection = [reference.id, other.id]
        try #require(model.requestConfirmation(.trashReferences([reference])))
        let moveToTrash = try #require(model.confirmation)
        #expect(moveToTrash.detail.contains("“Example”"))
        #expect(try await library.references(in: .trash).isEmpty)
        model.confirm(moveToTrash)
        model.confirmation = nil
        try await waitForRevision(1, in: model)
        #expect(model.tableSelection == [other.id])
        let trashed = try #require(try await library.reference(id: reference.id))
        #expect(trashed.trashedAt != nil)
        #expect(!model.dropFiles([directory.appendingPathComponent("Notes.txt")], on: trashed))

        model.selectScope(.trash)
        await model.loadTable(model.tableQuery)
        model.tableSelection = [reference.id]
        model.restore(trashed)
        try await waitForRevision(2, in: model)
        #expect(model.tableSelection.isEmpty)
        #expect(try await library.reference(id: reference.id) == reference)
        await model.loadTable(model.tableQuery)
        #expect(model.tableRows.isEmpty)
    }
}

@Test(arguments: [false, true])
func newReferenceAppearsSelectedInUnfiledItems(fromBibTeX: Bool) async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let model = LibraryWindowModel(store: library)
        model.selectScope(.trash)
        model.tableSearch = "Previous search"
        model.showsInspector = false

        let metadata = ReferenceMetadata(citationKey: "SystemT", entryType: "book", fields: ["title": "{System T}"])
        if fromBibTeX {
            try await model.createReference(fromBibTeX: BibLaTeX.serialize(metadata))
        } else {
            try await model.createReference(metadata)
        }

        let references = try await library.references(in: .unfiled)
        #expect(references.map(\.metadata) == [metadata])
        #expect(model.tableScope == .unfiled)
        #expect(model.tableSearch.isEmpty)
        #expect(model.showsInspector)
        await model.loadTable(model.tableQuery)
        #expect(model.selectedReference == references.first)
    }
}

@Test func libraryAndUnfiledExportsIgnoreSearchAndExcludeTrash() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let collection = try await library.createCollection(named: "Type systems")
        let collected = try await library.createReference(ReferenceMetadata(citationKey: "SystemT", entryType: "book"))
        try await library.setMembership(.init(collectionID: collection.id, referenceID: collected.id), isMember: true)
        let unfiled = try await library.createReference(ReferenceMetadata(citationKey: "SystemF", entryType: "article"))
        let trashed = try await library.createReference(ReferenceMetadata(citationKey: "Old", entryType: "misc"))
        try await library.moveReferenceToTrash(id: trashed.id)

        let model = LibraryWindowModel(store: library)
        model.selectScope(.collection(collection.id))
        model.tableSearch = "SystemT"
        let full = directory.appendingPathComponent(BibliographyExportSource.library.filename())
        await model.exportBibliography(.library, to: full)
        #expect(full.lastPathComponent == "Library.bib")
        #expect(try BibLaTeX.references(from: Data(contentsOf: full)) == [unfiled.metadata, collected.metadata])

        model.selectScope(.unfiled)
        model.tableSearch = "No matches"
        #expect(model.defaultBibliographyExportSource == .unfiled)
        let onlyUnfiled = directory.appendingPathComponent(BibliographyExportSource.unfiled.filename())
        await model.exportBibliography(.unfiled, to: onlyUnfiled)
        #expect(onlyUnfiled.lastPathComponent == "Unfiled Items.bib")
        #expect(try BibLaTeX.references(from: Data(contentsOf: onlyUnfiled)) == [unfiled.metadata])
        model.selectScope(.trash)
        #expect(model.defaultBibliographyExportSource == .library)
    }
}

@Test func collectionExportUsesTheRequestedCollectionsActiveDirectMembers() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let collection = try await library.createCollection(named: "Types/Logic")
        let child = try await library.createCollection(named: "Logic", parentID: collection.id)
        let directEntries = Data("@book{SystemT,} @book{Old,}".utf8)
        let entries = try await library.importBibLaTeX(directEntries, into: collection.id)
        let trashed = try #require(entries.last)
        try await library.moveReferenceToTrash(id: trashed.id)
        try await library.importBibLaTeX(Data("@book{ChildOnly,}".utf8), into: child.id)

        let model = LibraryWindowModel(store: library)
        await model.loadCollections()
        model.selectScope(.collection(child.id))
        model.tableSearch = "Unrelated search"
        #expect(model.defaultBibliographyExportSource == .collection(child))
        let source = BibliographyExportSource.collection(collection)
        model.showBibliographyExporter(startingAt: source)
        let options = try #require(model.bibliographyExportOptions)
        #expect(options.sources[options.initialIndex] == source)
        model.bibliographyExportOptions = nil
        let destination = directory.appendingPathComponent(source.filename())
        await model.exportBibliography(source, to: destination)
        #expect(destination.lastPathComponent == "Types-Logic.bib")
        #expect(try BibLaTeX.references(from: Data(contentsOf: destination)).map(\.citationKey) == ["SystemT"])
    }
}

@Test func selectedExportPreservesFieldsAndSearchPrunesSelection() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let systemT = try await library.createReference(ReferenceMetadata(
            citationKey: "SystemT", entryType: "book", fields: ["custom": "{{System T} notes}"]
        ))
        let systemF = try await library.createReference(ReferenceMetadata(citationKey: "SystemF", entryType: "article"))
        try await library.createReference(ReferenceMetadata(citationKey: "Other", entryType: "misc"))

        let model = LibraryWindowModel(store: library)
        await model.loadTable(model.tableQuery)
        model.tableSelection = [systemT.id, systemF.id]
        #expect(model.selectedReference == nil)

        let selection = model.tableRows.filter { model.tableSelection.contains($0.id) }.map(\.reference)
        let source = BibliographyExportSource.selection(selection)
        let destination = directory.appendingPathComponent(source.filename())
        await model.exportBibliography(source, to: destination)
        #expect(destination.lastPathComponent == "References.bib")
        #expect(try BibLaTeX.references(from: Data(contentsOf: destination)) == [systemF.metadata, systemT.metadata])

        let json = directory.appendingPathComponent(source.filename(for: .json))
        #expect(json.lastPathComponent == "References.json")
        await model.exportBibliography(source, format: .json, to: json)
        let metadata = [systemF.metadata, systemT.metadata]
        #expect(try JSONDecoder().decode([ReferenceMetadata].self, from: Data(contentsOf: json)) == metadata)
        #expect(try String(contentsOf: json, encoding: .utf8) == BibLaTeX.structuredJSON(for: metadata))

        model.tableSearch = "SystemT"
        await model.loadTable(model.tableQuery)
        #expect(model.tableSelection == [systemT.id])
        #expect(model.selectedReference == systemT)

        model.selectScope(.trash)
        #expect(model.tableSelection.isEmpty)
    }
}

@Test func exportingASelectionAsAnArchivePreservesAvailableAttachmentsAndReportsMissingOnes() async throws {
    try await withTemporaryLibrary { @MainActor _, directory in
        let library = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let selected = try await library.createReference(.init(citationKey: "Selected", entryType: "book"))
        try await library.createReference(.init(citationKey: "Unselected", entryType: "article"))
        let availableSource = directory.appendingPathComponent("Available.txt")
        let missingSource = directory.appendingPathComponent("Missing.txt")
        let contents = Data("Preserve these bytes".utf8)
        try contents.write(to: availableSource)
        try Data("Missing".utf8).write(to: missingSource)
        try await library.attachFile(at: availableSource, to: selected.id)
        let missing = try await library.attachFile(at: missingSource, to: selected.id)
        try await FileManager.default.removeItem(at: library.attachmentFile(for: selected.id, attachmentID: missing.id))

        let model = LibraryWindowModel(store: library)
        let destination = directory.appendingPathComponent("Selection.aar")
        await model.exportBibliography(.selection([selected]), format: .archive, to: destination)
        #expect(!model.working)
        #expect(model.notice?.title == "Archive Export Complete")
        #expect(model.notice?.message.contains("Missing.txt") == true)

        let archive = try DirectoryBibliographyImport(contentsOf: destination)
        #expect(archive.references == [selected.metadata])
        #expect(archive.missingAttachmentNames() == ["Missing.txt"])
        let target = try SQLiteLibrary(directory: directory.appendingPathComponent("Target"))
        let imported = try await target.importDirectoryBibliography(archive)
        let reference = try #require(imported.first)
        let attachments = try await target.attachments(for: reference.id)
        let available = try #require(attachments.first { $0.originalFilename == "Available.txt" })
        let managed = try await target.attachmentFile(for: reference.id, attachmentID: available.id)
        #expect(try Data(contentsOf: managed) == contents)
    }
}

@Test func copyBibliographyWritesSelectedEntriesInTableOrder() async throws {
    try await withTemporaryLibrary { @MainActor library, _ in
        let first = try await library.createReference(.init(
            citationKey: "First", entryType: "article", fields: ["title": "{Alpha}", "custom": "{{Keep} this}"]
        ))
        let second = try await library.createReference(.init(
            citationKey: "Second", entryType: "book", fields: ["title": "{Zeta}"]
        ))
        try await library.createReference(.init(citationKey: "Unselected", entryType: "misc"))
        let model = LibraryWindowModel(store: library)
        await model.loadTable(model.tableQuery)
        model.tableSort[0].order = .reverse
        model.tableSelection = [first.id, second.id]

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        model.copyBibliography(model.selectedReferences, to: pasteboard)
        let text = try #require(pasteboard.string(forType: .string))
        #expect(try BibLaTeX.references(from: Data(text.utf8)) == [second.metadata, first.metadata])

        model.tableSelection = []
        model.copyBibliography(model.selectedReferences, to: pasteboard)
        #expect(pasteboard.string(forType: .string) == text)
    }
}

@Test func bibliographyConflictReviewCancelsOrCommitsTheWholeBatch() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let original = try await library.createReference(.init(citationKey: "Shared", entryType: "book"))
        let collection = try await library.createCollection(named: "Reading")
        let first = directory.appendingPathComponent("first.bib")
        let second = directory.appendingPathComponent("second.bib")
        try Data("@book{Shared, custom={Preserve me}} @book{Unique,}".utf8).write(to: first)
        try Data("@book{Shared-2,} @article{Shared, title={Another work}}".utf8).write(to: second)
        let model = LibraryWindowModel(store: library)

        try #require(model.dropBibliographies([first, second], in: .collection(collection.id)))
        try await waitForRevision(1, in: model)
        let initial = try #require(model.bibliographyImport)
        #expect(initial.groups.first?.existing?.id == original.id)
        #expect(initial.groups.first?.indices == [0, 3])
        #expect(initial.key(at: 0) == "Shared-3")
        #expect(initial.key(at: 3) == "Shared-4")
        model.bibliographyImport = nil
        #expect(try await library.references(in: .library) == [original])

        try #require(model.dropBibliographies([first, second], in: .collection(collection.id)))
        try await waitForRevision(2, in: model)
        let draft = try #require(model.bibliographyImport)
        draft.keys[0] = "Unique"
        #expect(draft.issues[0] != nil)
        draft.keys[0] = "Renamed"
        draft.skipped.insert(3)
        #expect(draft.issues.isEmpty)

        // Another writer claims the edited key before confirmation.
        let concurrent = try await library.createReference(.init(citationKey: "Renamed", entryType: "book"))
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport === draft)
        #expect(draft.groups.contains { $0.existing?.id == concurrent.id })
        #expect(draft.issues[0] != nil)
        #expect(try await library.references(in: .collection(collection.id)).isEmpty)

        draft.keys[0] = "Final"
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport == nil)
        let imported = try await library.references(in: .collection(collection.id))
        #expect(imported.map(\.metadata.citationKey) == ["Final", "Shared-2", "Unique"])
        #expect(imported.first?.metadata.fields["custom"] == "{Preserve me}")
        #expect(try await library.reference(id: original.id) == original)
    }
}

@Test(arguments: [false, true])
func bibliographyConflictReviewGroupsThreeEntries(keyAlreadyStored: Bool) async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        var existing: BibliographicReference?
        if keyAlreadyStored {
            existing = try await library.createReference(.init(citationKey: "Shared", entryType: "book"))
        }
        let collection = try await library.createCollection(named: "Reading")
        let source = directory.appendingPathComponent("repeated.bib")
        try Data("""
            @book{Shared, title={First}}
            @article{Shared, title={Second}}
            @misc{Shared, title={Third}}
            """.utf8).write(to: source)

        let model = LibraryWindowModel(store: library)
        try #require(model.dropBibliographies([source], in: .collection(collection.id)))
        try await waitForRevision(1, in: model)

        let draft = try #require(model.bibliographyImport)
        #expect(draft.groups.count == 1)
        let group = try #require(draft.groups.first)
        #expect(group.key == "Shared")
        #expect(group.existing?.reference == existing)
        #expect(group.indices == [0, 1, 2])
        #expect(group.indices.map { draft.previews[$0]?.title } == ["First", "Second", "Third"])
        let suggestedKeys = keyAlreadyStored ? ["Shared-2", "Shared-3", "Shared-4"] : ["Shared", "Shared-2", "Shared-3"]
        #expect(group.indices.map { draft.key(at: $0) } == suggestedKeys)
        #expect(draft.issues.isEmpty)

        draft.keys[2] = suggestedKeys[1]
        #expect(Set(draft.issues.keys) == [1, 2])
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport === draft)
        #expect(try await library.references(in: .collection(collection.id)).isEmpty)

        draft.keys[2] = "Third"
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport == nil)
        let imported = try await library.references(in: .collection(collection.id))
        #expect(imported.map(\.metadata.citationKey) == Array(suggestedKeys.prefix(2)) + ["Third"])
        #expect(imported.map { $0.metadata.fields["title"] } == ["{First}", "{Second}", "{Third}"])
        if let existing {
            #expect(try await library.reference(id: existing.id) == existing)
        }
    }
}

@MainActor
@Test(arguments: [false, true])
func archiveConflictsKeepAttachmentsWithRenamedReferencesAndSkipTheRest(extracted: Bool) async throws {
    try await withTemporaryLibrary { @MainActor target, directory in
        let source = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let collection = try await source.createCollection(named: "Reading List")
        let renamed = try await source.createReference(.init(citationKey: "Rename", entryType: "book"))
        let skipped = try await source.createReference(.init(citationKey: "Skip", entryType: "book"))
        try await source.addReferences([renamed.id, skipped.id], to: collection.id)

        let note = directory.appendingPathComponent("note.txt")
        try Data("archive note".utf8).write(to: note)
        try await source.attachFile(at: note, to: renamed.id)
        try await source.attachFile(at: note, to: skipped.id)
        let archive = directory.appendingPathComponent("Reading List.aar")
        _ = try await source.exportBibliographyArchive(.scope(.library), to: archive)
        _ = try await target.createReference(renamed.metadata)
        _ = try await target.createReference(skipped.metadata)

        let model = LibraryWindowModel(store: target)
        let unpacked = try DirectoryBibliographyImport(contentsOf: archive)
        defer { withExtendedLifetime(unpacked) {} }
        model.handleFiles([extracted ? unpacked.directory : archive], for: .importBibliography(.library))
        try await waitForRevision(1, in: model)
        let draft = try #require(model.bibliographyImport)
        #expect(draft.groups.map(\.key) == ["Rename", "Skip"])
        #expect(try await target.collections().isEmpty)
        draft.keys[0] = "RenamedInReview"
        draft.skipped.insert(1)
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport == nil)

        let refs = try await target.references(in: .library)
        #expect(refs.map(\.metadata.citationKey) == ["Rename", "RenamedInReview", "Skip"])
        let imported = try #require(refs.first { $0.metadata.citationKey == "RenamedInReview" })
        let attachments = try await target.attachments(for: imported.id)
        #expect(attachments.map(\.originalFilename) == ["note.txt"])
        let restoredCollection = try #require(try await target.collections().first)
        #expect(try await target.references(in: .collection(restoredCollection.id)) == [imported])
    }
}

@Test(arguments: [false, true])
func archiveOverwriteMergesOrReplacesAttachments(replace: Bool) async throws {
    try await withTemporaryLibrary { @MainActor target, directory in
        let source = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let metadata = ReferenceMetadata(citationKey: "Shared", entryType: "article", fields: ["title": "{Updated}"])
        let incoming = try await source.createReference(metadata)
        let original = try await target.createReference(.init(
            citationKey: "Shared", entryType: "book", fields: ["title": "{Old}", "note": "{Old only}"]
        ))
        let incomingCollection = try await source.createCollection(named: "Incoming Collection")
        try await source.addReferences([incoming.id], to: incomingCollection.id)
        let localCollection = try await target.createCollection(named: "Local Collection")
        try await target.addReferences([original.id], to: localCollection.id)
        let note = directory.appendingPathComponent("note.txt")
        try Data("local".utf8).write(to: note)
        let existing = try await target.attachFile(at: note, to: original.id)
        let existingFile = try await target.attachmentFile(for: original.id, attachmentID: existing.id)
        try Data("incoming".utf8).write(to: note)
        try await source.attachFile(at: note, to: incoming.id)

        let archive = directory.appendingPathComponent("Overwrite.aar")
        _ = try await source.exportBibliographyArchive(.scope(.library), to: archive)
        let model = LibraryWindowModel(store: target)
        model.handleFiles([archive], for: .importBibliography(.collection(localCollection.id)))
        try await waitForRevision(1, in: model)
        let draft = try #require(model.bibliographyImport)
        let reviewed = try #require(draft.groups.first?.existing?.reference)
        draft.resolve(.overwrite, at: 0, existing: reviewed)
        if replace { draft.replacingAttachments.insert(0) }
        #expect(draft.issues.isEmpty)
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport == nil)

        let expected = BibliographicReference(id: original.id, metadata: metadata)
        #expect(try await target.references(in: .library) == [expected])
        let attachments = try await target.attachments(for: original.id)
        #expect(attachments.map(\.originalFilename) == (replace ? ["note.txt"] : ["note.txt", "note.txt"]))
        #expect(FileManager.default.fileExists(atPath: existingFile.path) == !replace)
        let imported = try #require(attachments.last)
        let importedFile = try await target.attachmentFile(for: original.id, attachmentID: imported.id)
        #expect(try Data(contentsOf: importedFile) == Data("incoming".utf8))
        if !replace { #expect(attachments.first?.id == existing.id) }
        let collections = try await target.collections()
        let memberships = try await target.memberships(for: original.id)
        #expect(Set(memberships.map(\.collectionID)) == Set(collections.map(\.id)))
        #expect(Set(collections.map(\.name)) == ["Local Collection", "Incoming Collection"])
    }
}

@Test func bibliographyOverwriteRequiresReviewAfterAnInterveningEdit() async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let original = try await library.createReference(.init(
            citationKey: "Shared", entryType: "book", fields: ["title": "{Old}"]
        ))
        let attachmentFile = directory.appendingPathComponent("note.txt")
        try Data("local".utf8).write(to: attachmentFile)
        let attachment = try await library.attachFile(at: attachmentFile, to: original.id)
        let bibliography = directory.appendingPathComponent("Overwrite.bib")
        try Data("@article{Shared,title={New}}".utf8).write(to: bibliography)
        let model = LibraryWindowModel(store: library)
        model.handleFiles([bibliography], for: .importBibliography(.library))
        try await waitForRevision(1, in: model)
        let draft = try #require(model.bibliographyImport)
        draft.resolve(.overwrite, at: 0, existing: try #require(draft.groups.first?.existing?.reference))
        let edited = try await library.updateReference(id: original.id, changes: .init(fields: ["title": "{Edited}"]))
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport === draft)
        #expect(draft.resolution(at: 0) == .rename)
        #expect(try await library.reference(id: original.id) == edited)
        let updated = try #require(draft.groups.first?.existing?.reference)
        #expect(updated == edited)
        draft.resolve(.overwrite, at: 0, existing: updated)
        await model.finishBibliographyImport(draft)
        #expect(model.bibliographyImport == nil)
        #expect(try await library.reference(id: original.id)?.metadata.fields == ["title": "{New}"])
        #expect(try await library.attachments(for: original.id) == [attachment])
    }
}

private enum ArchiveDropTarget: CaseIterable {
    case referenceList, referenceRow, collection
}

@Test(arguments: ArchiveDropTarget.allCases)
private func draggingAnArchiveImportsItsReferences(dropTarget: ArchiveDropTarget) async throws {
    try await withTemporaryLibrary { @MainActor target, directory in
        let source = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let entry = try await source.createReference(.init(citationKey: "Incoming", entryType: "book"))
        let archive = directory.appendingPathComponent("Selection.aar")
        _ = try await source.exportBibliographyArchive(.references([entry.id]), to: archive)

        let existing = try await target.createReference(.init(citationKey: "Existing", entryType: "book"))
        let collection = try await target.createCollection(named: "Reading List")
        let model = LibraryWindowModel(store: target)
        model.selectScope(.collection(collection.id))

        let accepted: Bool
        switch dropTarget {
        case .referenceList: accepted = model.dropBibliographies([archive], in: model.tableScope)
        case .referenceRow: accepted = model.dropOnReferenceRow([archive], reference: existing)
        case .collection: accepted = model.dropInSidebar([.bibliography(archive)], in: .collection(collection.id))
        }
        try #require(accepted)
        try await waitForRevision(1, in: model)
        #expect(model.notice == nil)
        #expect(try await target.attachments(for: existing.id).isEmpty)
        #expect(try await target.references(in: .collection(collection.id)).map(\.metadata) == [entry.metadata])
    }
}

@Test func importingAnArchiveReportsAnAttachmentThatWasAlreadyMissing() async throws {
    try await withTemporaryLibrary { @MainActor target, directory in
        let source = try SQLiteLibrary(directory: directory.appendingPathComponent("Source"))
        let entry = try await source.createReference(.init(citationKey: "Incoming", entryType: "book"))
        let file = directory.appendingPathComponent("Missing.txt")
        try Data("Missing".utf8).write(to: file)
        let missing = try await source.attachFile(at: file, to: entry.id)
        try await FileManager.default.removeItem(at: source.attachmentFile(for: entry.id, attachmentID: missing.id))
        let archive = directory.appendingPathComponent("Incoming.aar")
        #expect(try await source.exportBibliographyArchive(.references([entry.id]), to: archive) == [missing])

        let collection = try await target.createCollection(named: "Reading")
        let model = LibraryWindowModel(store: target)
        model.selectScope(.collection(collection.id))
        try #require(model.dropBibliographies([archive], in: model.tableScope))
        try await waitForRevision(1, in: model)

        let imported = try await target.references(in: .collection(collection.id))
        #expect(imported.map(\.metadata) == [entry.metadata])
        let reference = try #require(imported.first)
        let attachments = try await target.attachments(for: reference.id)
        #expect(attachments.map(\.originalFilename) == ["Missing.txt"])
        await #expect(throws: LibraryError.noAvailableAttachments(reference.id)) {
            try await target.attachmentFile(for: reference.id)
        }
        #expect(model.notice?.title == "Archive Import Complete")
        #expect(model.notice?.message.contains("Missing.txt") == true)
    }
}

private enum InvalidBibliographyManifest: CaseIterable {
    case duplicateBibliographyPath, unknownMembership, collectionCycle
}

@Test(arguments: InvalidBibliographyManifest.allCases)
private func malformedManifestsLeaveTheLibraryUntouched(problem: InvalidBibliographyManifest) async throws {
    try await withTemporaryLibrary { @MainActor library, directory in
        let root = directory.appendingPathComponent("Extracted")
        let folder = root.appendingPathComponent("Example")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("@book{Example,}".utf8).write(to: folder.appendingPathComponent("Example.bib"))
        try Data("Attachment".utf8).write(to: folder.appendingPathComponent("Paper.txt"))
        let entry = """
        {"bib":"Example/Example.bib","collection_ids":["reading"],
         "attachments":[{"file":"Paper.txt","original_filename":"Paper.txt"}]}
        """
        let collection = #"{"id":"reading","name":"Reading","parent_id":null}"#
        let (references, collections, error) = switch problem {
        case .duplicateBibliographyPath:
            ("\(entry),\(entry)", collection, "Invalid or repeated bibliography path")
        case .unknownMembership:
            (entry, "", "Invalid collection membership")
        case .collectionCycle:
            (entry, #"{"id":"reading","name":"Reading","parent_id":"reading"}"#, "missing parent or a cycle")
        }
        let manifest = """
        {"format":"tinyrefs-export","schema_version":1,"references":[\(references)],"collections":[\(collections)]}
        """
        try Data(manifest.utf8).write(to: root.appendingPathComponent("manifest.json"))

        let model = LibraryWindowModel(store: library)
        try #require(model.dropBibliographies([root], in: .library))
        try await waitForRevision(1, in: model)
        #expect(model.notice?.message.contains(error) == true)
        #expect(model.bibliographyImport == nil)
        #expect(try await library.references(in: .library).isEmpty)
        #expect(try await library.collections().isEmpty)
        let attachments = directory.appendingPathComponent("attachments")
        #expect(try FileManager.default.contentsOfDirectory(atPath: attachments.path).isEmpty)
    }
}

@MainActor
private func waitForRevision(_ revision: Int, in model: LibraryWindowModel) async throws {
    try await waitForWindowState { model.revision >= revision }
    try #require(model.revision == revision)
    #expect(!model.working)
}

@MainActor
private func waitForWindowState(_ condition: () -> Bool) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(5)
    while !condition() && clock.now < deadline {
        try await clock.sleep(for: .milliseconds(10))
    }
    try #require(condition(), "Expected the window state to change before the deadline")
}
