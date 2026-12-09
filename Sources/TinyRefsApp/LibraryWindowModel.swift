import Foundation
import Observation
import TinyRefs

typealias LibraryStore = ReferenceStore & CollectionStore & AttachmentStore

@MainActor @Observable
final class LibraryWindowModel {
    struct Query: Equatable {
        let scope: ReferenceScope
        let search: String
        let revision: Int
    }

    struct DetailsRequest: Equatable {
        let id: UUID?
        let revision: Int
    }

    struct Details {
        let row: ReferenceRow
        let collectionIDs: Set<UUID>
        let attachments: [AttachmentRecord]
        var reference: BibliographicReference { row.reference }
    }

    struct CollectionNode: Identifiable {
        let collection: LibraryCollection
        let children: [CollectionNode]
        var id: UUID { collection.id }
    }

    var store: (any LibraryStore)?
    private(set) var libraryDirectory: URL?
    private(set) var opening = false
    var startupError: String?
    var working = false
    var revision = 0
    var collections: [LibraryCollection] = []
    var tableRows: [ReferenceRow] = []
    private var loadedTableQuery: Query?
    var details: Details?
    var openableReferences: Set<UUID> = []
    var notice: WindowNotice?
    var editor: LibraryEditor?
    var bibliographyImport: BibliographyImport?
    var bibliographyExportOptions: BibliographyExportOptions?
    var confirmation: LibraryConfirmation?
    var filePicker: LibraryFilePicker?

    var showsNavigator = true
    var showsInspector = true
    var referenceSearchRequest = 0
    var tableScope: ReferenceScope = .library
    var tableSearch = ""
    var tableSelection: Set<UUID> = []
    private(set) var hasExplicitTableSort = false
    var tableSort = [KeyPathComparator(\ReferenceRow.title, comparator: .localizedStandard)] {
        didSet { hasExplicitTableSort = true }
    }
    var expandedCollections: Set<UUID> = []

    init(store: (any LibraryStore)? = nil) { self.store = store }

    var canOpenLibrary: Bool {
        !working && editor == nil && bibliographyImport == nil && bibliographyExportOptions == nil
            && confirmation == nil && filePicker == nil
    }
    var canBackUpLibrary: Bool { store is SQLiteLibrary && canOpenLibrary }
    var canExportBibliography: Bool { store != nil && canOpenLibrary }
    var canImportFromClipboard: Bool { store != nil && canOpenLibrary }
    var canImportBibliographyFromFile: Bool { store != nil && canOpenLibrary && tableScope.allowsImport }
    var selectedCollection: LibraryCollection? {
        guard let id = tableScope.collectionID else { return nil }
        return collections.first(where: { $0.id == id })
    }

    var tableQuery: Query {
        Query(scope: tableScope, search: tableSearch.trimmingCharacters(in: .whitespacesAndNewlines), revision: revision)
    }
    var hasCurrentTableResults: Bool { loadedTableQuery == tableQuery }
    var sortedTableRows: [ReferenceRow] {
        let rows = tableRows.sorted(using: tableSort)
        guard !hasExplicitTableSort, let query = loadedTableQuery, !query.search.isEmpty else { return rows }

        let search = query.search.lowercased()
        let exactMatches = rows.filter { $0.key.lowercased() == search || $0.structured.doi?.lowercased() == search }
        let exactIDs = Set(exactMatches.map(\.id))
        return exactMatches + rows.filter { !exactIDs.contains($0.id) }
    }
    var detailsRequest: DetailsRequest { DetailsRequest(id: inspectedReferenceID, revision: revision) }
    var selectedReference: BibliographicReference? { selectedRow?.reference }
    var selectedReferences: [BibliographicReference] {
        guard !tableSelection.isEmpty else { return [] }
        if let selectedReference { return [selectedReference] }
        return sortedTableRows.filter { tableSelection.contains($0.id) }.map(\.reference)
    }
    var selectedRow: ReferenceRow? {
        guard let id = inspectedReferenceID else { return nil }
        if let details, details.row.id == id { return details.row }
        return tableRows.first(where: { $0.id == id })
    }
    private var inspectedReferenceID: UUID? {
        tableSelection.count == 1 ? tableSelection.first : nil
    }
    var collectionTree: [CollectionNode] {
        let groups = Dictionary(grouping: collections, by: \.parentID)
        func nodes(under id: UUID?) -> [CollectionNode] {
            (groups[id] ?? []).map { CollectionNode(collection: $0, children: nodes(under: $0.id)) }
        }
        return nodes(under: nil)
    }

    func openLibrary(at url: URL, createIfMissing: Bool = false) async {
        guard canOpenLibrary else { return }
        opening = true
        working = true
        startupError = nil
        defer {
            opening = false
            working = false
        }
        do {
            let library = try await Task.detached {
                if createIfMissing { return try SQLiteLibrary(directory: url) }
                return try SQLiteLibrary(existingAt: url)
            }.value
            try Task.checkCancellation()
            store = library
            libraryDirectory = library.databaseURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
            collections = []
            expandedCollections = []
            tableScope = .library
            tableSearch = ""
            tableRows = []
            loadedTableQuery = nil
            tableSelection = []
            details = nil
            openableReferences = []
            revision += 1
        } catch is CancellationError {
            return
        } catch {
            if store == nil {
                startupError = error.localizedDescription
            } else {
                report(error)
            }
        }
    }

    func loadCollections() async {
        guard let store else { return }
        let requestedRevision = revision
        do {
            let updated = try await store.collections()
            try Task.checkCancellation()
            guard requestedRevision == revision else { return }
            collections = updated
            if let id = tableScope.collectionID, !updated.contains(where: { $0.id == id }) {
                selectScope(.library)
            }
        } catch { report(error) }
    }

    func loadTable(_ query: Query) async {
        guard let store else { return }
        do {
            if !query.search.isEmpty { try await Task.sleep(for: .milliseconds(150)) }
            let references = try await store.references(in: query.scope, matching: query.search)
            try Task.checkCancellation()
            let rows = try await ReferenceRow.prepare(references)
            try Task.checkCancellation()
            guard query == tableQuery else { return }
            tableRows = rows
            loadedTableQuery = query
            tableSelection.formIntersection(rows.map(\.id))
        } catch { report(error) }
    }

    func loadDetails(_ request: DetailsRequest) async {
        guard let id = request.id, let store else {
            details = nil
            return
        }
        if details?.reference.id != id { details = nil }
        do {
            guard let reference = try await store.reference(id: id) else {
                if request == detailsRequest { details = nil }
                return
            }
            async let memberships = store.memberships(for: id)
            async let attachments = store.attachments(for: id)
            let row = try ReferenceRow(reference, BibLaTeX.structuredFields(for: reference.metadata))
            let result = try await Details(
                row: row,
                collectionIDs: Set(memberships.map(\.collectionID)),
                attachments: attachments
            )
            try Task.checkCancellation()
            if request == detailsRequest { details = result }
        } catch { report(error) }
    }

    func requestBibliographyFileImport() {
        guard canImportBibliographyFromFile else { return }
        filePicker = .importBibliography(tableScope)
    }

    func selectScope(_ scope: ReferenceScope) {
        guard tableScope != scope else { return }
        tableScope = scope
        tableSelection = []
        tableRows = []
        loadedTableQuery = nil
    }

    func setExpanded(_ expanded: Bool, collectionID: UUID) {
        if expanded { expandedCollections.insert(collectionID) } else { expandedCollections.remove(collectionID) }
    }

    func canParentCollection(_ collectionID: UUID, under parentID: UUID) -> Bool {
        var ancestorID: UUID? = parentID
        var visited: Set<UUID> = [collectionID]
        while let id = ancestorID {
            guard visited.insert(id).inserted,
                  let ancestor = collections.first(where: { $0.id == id }) else { return false }
            ancestorID = ancestor.parentID
        }
        return true
    }

    func report(_ error: any Error) {
        guard !(error is CancellationError) else { return }
        notice = WindowNotice(title: "TinyRefs", message: error.localizedDescription)
    }

    func perform<T>(_ operation: (any LibraryStore) async throws -> T) async throws -> T {
        guard let store else { throw WindowError.libraryUnavailable }
        guard !working else { throw WindowError.libraryBusy }
        working = true
        defer {
            working = false
            revision += 1
        }
        return try await operation(store)
    }

    func run(_ operation: @escaping @MainActor (any LibraryStore) async throws -> Void) {
        Task {
            do { try await perform(operation) } catch { report(error) }
        }
    }
}

extension ReferenceScope {
    var collectionID: UUID? {
        if case .collection(let id) = self { return id }
        return nil
    }
    var allowsImport: Bool { self != .trash }
}

struct WindowNotice {
    let title: String
    let message: String
}

enum WindowError: LocalizedError {
    case libraryUnavailable, libraryBusy, invalidLibraryName
    case duplicateField(String), incompleteField, expectedSingleReference, cannotOpen(String)
    case cannotCopyBibliography
    case emptyBibliographyClipboard
    case mixedBibliographyImport

    var errorDescription: String? {
        switch self {
        case .libraryUnavailable: "The library is unavailable."
        case .libraryBusy: "Wait for the current library operation to finish."
        case .invalidLibraryName: "Enter a valid folder name."
        case .duplicateField(let name): "The field '\(name)' appears more than once."
        case .incompleteField: "Enter a name and a BibLaTeX expression for each field."
        case .expectedSingleReference: "Enter one BibTeX entry to create a reference."
        case .cannotOpen(let name): "macOS could not open '\(name)'."
        case .cannotCopyBibliography: "macOS could not copy the bibliography to the clipboard."
        case .emptyBibliographyClipboard: "The clipboard has no text to import."
        case .mixedBibliographyImport: "Select one archive file or export folder, or select BibTeX files."
        }
    }
}
