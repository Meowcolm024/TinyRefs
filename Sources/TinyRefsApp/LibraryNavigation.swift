import CoreTransferable
import Foundation
import QuickLook
import SwiftUI
import TinyRefs
import UniformTypeIdentifiers

struct ReferenceRow: Identifiable {
    let reference: BibliographicReference
    let structured: StructuredBibliographyFields
    let title: String
    let author: String
    let year: String
    let key: String
    var id: UUID { reference.id }

    init(_ reference: BibliographicReference, _ structured: StructuredBibliographyFields) {
        self.reference = reference
        self.structured = structured
        key = reference.metadata.citationKey
        title = structured.title ?? key
        author = structured.authors.map(\.displayName).joined(separator: "; ")
        let date = structured.date
        year = (date?.start ?? date?.end).map { String($0.year) } ?? date?.text ?? ""
    }

    static func prepare(_ references: [BibliographicReference]) async throws -> [Self] {
        try await Task.detached(priority: .userInitiated) {
            let fields = try BibLaTeX.structuredFields(for: references.map(\.metadata))
            return zip(references, fields).map(Self.init)
        }.value
    }
}

struct ReferenceDrag: Codable, Sendable, Transferable {
    static let contentType = UTType(exportedAs: "io.github.meowcolm024.tinyrefs.reference-drag", conformingTo: .data)

    let referenceIDs: [UUID]
    var isTrashed = false
    var libraryDirectory: URL?

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType).visibility(.ownProcess)
    }
}

struct ReferenceDragItem: Transferable {
    static let bibliographyContentType = UTType(importedAs: "org.tug.tex.bibtex", conformingTo: .plainText)

    let references: [BibliographicReference]
    let libraryDirectory: URL?

    private var internalDrag: ReferenceDrag {
        ReferenceDrag(referenceIDs: references.map(\.id), isTrashed: references.first?.trashedAt != nil,
                      libraryDirectory: libraryDirectory)
    }

    private var bibliographyName: String {
        guard references.count == 1, let key = references.first?.metadata.citationKey else { return "References" }
        let separators = CharacterSet(charactersIn: "/:").union(.controlCharacters)
        var name = key.components(separatedBy: separators).joined(separator: "-")
        while name.lowercased().hasSuffix(".bib") { name.removeLast(4) }
        name = String(name.drop(while: { $0 == "." }))
        return name.isEmpty ? "Reference" : name
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: bibliographyContentType) { item in
            try Data(BibLaTeX.serialize(item.references.map(\.metadata)).utf8)
        }
        // Finder appends the extension registered for the bibliography type.
        .suggestedFileName { $0.bibliographyName }
        ProxyRepresentation(exporting: \.internalDrag).visibility(.ownProcess)
    }
}

struct CollectionDrag: Codable, Sendable, Transferable {
    let collectionID: UUID
    var libraryDirectory: URL?

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: UTType(
            exportedAs: "io.github.meowcolm024.tinyrefs.collection-drag", conformingTo: .data
        ))
        .visibility(.ownProcess)
    }
}

enum CollectionDrop: Transferable {
    case collection(CollectionDrag)
    case reference(ReferenceDrag)
    case bibliography(URL)

    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation(importing: CollectionDrop.collection).visibility(.ownProcess)
        ProxyRepresentation(importing: CollectionDrop.reference).visibility(.ownProcess)
        ProxyRepresentation(importing: CollectionDrop.bibliography)
    }
}

struct ReferenceTable: View {
    @Bindable var model: LibraryWindowModel
    @State private var quickLookRequest: LibraryWindowModel.DetailsRequest?
    @State private var quickLookURL: URL?

    var body: some View {
        VStack(spacing: 0) {
            if !model.tableQuery.search.isEmpty {
                searchSummary
                Divider()
            }
            table
        }
    }

    private var searchSummary: some View {
        let scope = model.title(for: model.tableScope)
        let count = model.tableRows.count
        let summary = count == 1 ? "1 result in \(scope)" : "\(count) results in \(scope)"
        return Text(model.hasCurrentTableResults ? summary : "Search in \(scope)")
            .font(.callout)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
    }

    private var table: some View {
        let rows = model.sortedTableRows
        let isSearching = !model.tableQuery.search.isEmpty
        let sortOrder = Binding(
            get: { isSearching && !model.hasExplicitTableSort ? [] : model.tableSort },
            set: { if !$0.isEmpty { model.tableSort = $0 } }
        )
        return Table(of: ReferenceRow.self, selection: $model.tableSelection, sortOrder: sortOrder) {
            TableColumn("Title", value: \.title) { row in
                HStack(spacing: 6) {
                    Text(row.title)
                        .lineLimit(1)
                        .help(row.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if model.openableReferences.contains(row.id) {
                        Image(systemName: "paperclip")
                            .foregroundStyle(.secondary)
                            .help("Attachment available")
                            .accessibilityLabel("Attachment available")
                    }
                }
                .task(id: model.revision) { await model.refreshAttachmentAvailability(for: row.id) }
            }
            .width(min: 135, ideal: 290)
            TableColumn("Author", value: \.author) { row in
                Text(row.author).lineLimit(1).foregroundStyle(.secondary).help(row.author)
            }
            .width(min: 85, ideal: 160)
            TableColumn("Year", value: \.year) { row in
                Text(row.year).lineLimit(1).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 45, ideal: 62)
            TableColumn("Citation Key", value: \.key) { row in
                Text(row.key).lineLimit(1).foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 116)
        } rows: {
            ForEach(rows) { row in
                if row.reference.trashedAt == nil {
                    TableRow(row)
                        .draggable(ReferenceDragItem(references: [row.reference], libraryDirectory: model.libraryDirectory))
                        .dropDestination(for: URL.self) { urls in
                            _ = model.dropOnReferenceRow(urls, reference: row.reference)
                        }
                } else {
                    TableRow(row)
                        .draggable(ReferenceDragItem(
                            references: model.tableSelection.contains(row.id) ? model.selectedReferences : [row.reference],
                            libraryDirectory: model.libraryDirectory
                        ))
                }
            }
            .dropDestination(for: URL.self) { _, urls in
                _ = model.dropBibliographies(urls, in: model.tableScope)
            }
        }
        .contextMenu(forSelectionType: UUID.self) { ids in
            let references = rows.filter { ids.contains($0.id) }.map(\.reference)
            if references.isEmpty {
                emptyAreaMenu
            } else {
                Button("Export…") {
                    model.showBibliographyExporter(startingAt: .selection(references))
                }
                .disabled(!model.canExportBibliography)
                if references.count == 1, let reference = references.first {
                    Divider()
                    ReferenceMenu(model: model, reference: reference, scope: model.tableScope)
                } else {
                    Button("Copy Bibliography") { model.copyBibliography(references) }
                    if references.allSatisfy({ $0.trashedAt == nil }) {
                        AddToCollectionMenu(
                            model: model, referenceIDs: references.map(\.id),
                            existingIDs: Set([model.tableScope.collectionID].compactMap { $0 })
                        )
                        .labelStyle(.titleOnly)
                        ReferenceRemovalMenu(model: model, references: references, scope: model.tableScope)
                    }
                }
            }
        } primaryAction: { ids in
            if ids.count == 1, let row = rows.first(where: { ids.contains($0.id) }) {
                model.tableSelection = [row.id]
                model.openPreferredAttachment(for: row.reference, showInspectorIfUnavailable: true)
            }
        }
        .overlay {
            if rows.isEmpty {
                ZStack {
                    Color.clear
                        .contentShape(Rectangle())
                        .modifier(FileDropHighlight(enabled: model.tableScope.allowsImport && !model.working) {
                            model.dropBibliographies($0, in: model.tableScope)
                        })
                        .contextMenu { emptyAreaMenu }
                    if !isSearching {
                        ContentUnavailableView("No References", systemImage: "books.vertical")
                            .allowsHitTesting(false)
                    } else if model.hasCurrentTableResults {
                        ContentUnavailableView {
                            Label("No Matching References", systemImage: "magnifyingglass")
                        } actions: {
                            if model.tableScope != .library {
                                Button("Search Entire Library") { model.selectScope(.library) }
                            }
                            Button("Clear Search") {
                                model.tableSearch = ""
                                model.referenceSearchRequest += 1
                            }
                        }
                    }
                }
            }
        }
        .onKeyPress(.space, phases: .down) { press in
            guard press.modifiers.isEmpty, !model.working, model.detailsRequest.id != nil else { return .ignored }
            if quickLookURL != nil {
                quickLookURL = nil
            } else {
                quickLookRequest = model.detailsRequest
            }
            return .handled
        }
        // AppKit delivers the Mac Delete key as U+007F. SwiftUI's .delete is U+0008.
        .onKeyPress(keys: ["\u{7F}", .delete, .deleteForward], phases: .down) { press in
            guard press.modifiers.isEmpty || press.modifiers == .command else { return .ignored }
            return model.requestDeletionOfSelectedReferences(moveToTrash: press.modifiers == .command) ? .handled : .ignored
        }
        .onChange(of: model.detailsRequest) {
            quickLookRequest = nil
            quickLookURL = nil
        }
        .task(id: quickLookRequest) { await loadQuickLook() }
        .quickLookPreview($quickLookURL)
    }

    @ViewBuilder
    private var emptyAreaMenu: some View {
        Button("New Reference…") { model.editor = .newReference() }
        Button("Import…") { model.filePicker = .importBibliography(model.tableScope) }
            .disabled(!model.tableScope.allowsImport)
    }

    private func loadQuickLook() async {
        guard let request = quickLookRequest else { return }
        defer { if quickLookRequest == request, !Task.isCancelled { quickLookRequest = nil } }
        do {
            let url = try await model.quickLookAttachment(for: request)
            try Task.checkCancellation()
            if request == model.detailsRequest { quickLookURL = url }
        } catch {
            if request == model.detailsRequest, !Task.isCancelled { model.report(error) }
        }
    }
}

struct LibrarySidebar: View {
    let model: LibraryWindowModel
    @State private var receivingCollection = false

    var body: some View {
        List(selection: Binding<ReferenceScope?>(
            get: { model.tableScope },
            set: { if let scope = $0 { model.selectScope(scope) } }
        )) {
            Section {
                ScopeBranch(model: model, scope: .library, icon: "books.vertical")
                ScopeBranch(model: model, scope: .unfiled, icon: "tray")
            }
            Section {
                ForEach(model.collectionTree) { node in
                    ScopeBranch(model: model, scope: .collection(node.id), icon: "folder", children: node.children)
                }
            } header: {
                HStack {
                    Text("Collections")
                    Spacer(minLength: 0)
                    Button("New Collection", systemImage: "plus") { model.editor = .newCollection(nil) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help("New Collection")
                        .disabled(model.working)
                }
                .padding(.trailing, 12)
                .contentShape(Rectangle())
                .dropDestination(for: CollectionDrag.self) { items, _ in
                    guard items.count == 1, let item = items.first else { return false }
                    return model.dropCollection(item, into: nil)
                } isTargeted: { receivingCollection = $0 }
                .background(receivingCollection && !model.working ? Color.accentColor.opacity(0.18) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
            }
            Section {
                ScopeBranch(model: model, scope: .trash, icon: "trash")
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Library Navigator")
    }
}

private struct ScopeBranch: View {
    let model: LibraryWindowModel
    let scope: ReferenceScope
    let icon: String
    var children: [LibraryWindowModel.CollectionNode] = []
    @State private var receivingDrop = false

    var body: some View {
        if let id = scope.collectionID, !children.isEmpty {
            DisclosureGroup(isExpanded: Binding(
                get: { model.expandedCollections.contains(id) },
                set: { model.setExpanded($0, collectionID: id) }
            )) {
                ForEach(children) { child in
                    ScopeBranch(model: model, scope: .collection(child.id), icon: "folder", children: child.children)
                }
            } label: {
                label(leadingPadding: 6)
            }
            .tag(scope)
        } else {
            label().tag(scope)
        }
    }

    @ViewBuilder private func label(leadingPadding: CGFloat = 0) -> some View {
        let row = Label(model.title(for: scope), systemImage: icon)
            .padding(.leading, leadingPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .contextMenu {
                if let id = scope.collectionID, let collection = model.collections.first(where: { $0.id == id }) {
                    Button("New Subcollection…") { model.editor = .newCollection(id) }
                    Button("Rename Collection…") { model.editor = .renameCollection(collection) }
                    Button("Move Collection…") { model.editor = .moveCollection(collection) }
                    Button("Export…") {
                        model.showBibliographyExporter(startingAt: .collection(collection))
                    }
                    .disabled(!model.canExportBibliography)
                    Divider()
                    Button("Delete Collection…", role: .destructive) { model.confirmation = .deleteCollection(collection) }
                } else if scope == .library {
                    Button("New Collection…") { model.editor = .newCollection(nil) }
                }
            }

        if scope == .library || scope.collectionID != nil {
            Group {
                if let id = scope.collectionID {
                    row.draggable(CollectionDrag(collectionID: id, libraryDirectory: model.libraryDirectory))
                } else {
                    row
                }
            }
            .dropDestination(for: CollectionDrop.self) { items, _ in
                model.dropInCollections(items, collectionID: scope.collectionID)
            } isTargeted: { receivingDrop = $0 }
            .background(receivingDrop && !model.working ? Color.accentColor.opacity(0.18) : .clear,
                        in: RoundedRectangle(cornerRadius: 5))
        } else {
            row.modifier(FileDropHighlight(enabled: scope.allowsImport && !model.working) {
                model.dropBibliographies($0, in: scope)
            })
        }
    }
}

struct FileDropHighlight: ViewModifier {
    let enabled: Bool
    let accept: ([URL]) -> Bool
    @State private var targeted = false

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in enabled && accept(urls) }
            isTargeted: { targeted = $0 }
            .overlay {
                if enabled, targeted {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color.accentColor, lineWidth: 2)
                        .allowsHitTesting(false)
                }
            }
    }
}

struct ReferenceMenu: View {
    let model: LibraryWindowModel
    let reference: BibliographicReference
    let scope: ReferenceScope

    var body: some View {
        Button("Copy Citation Key") { model.copyCitationKey(reference) }
        Button("Copy Bibliography") { model.copyBibliography([reference]) }
        Button("Open Attachment in Default App") { model.openPreferredAttachment(for: reference) }
            .disabled(!model.openableReferences.contains(reference.id))
        Divider()
        if reference.trashedAt == nil {
            Button("Edit Reference…") { model.editor = .editReference(reference) }.disabled(model.working)
            Button("Add Attachment…") { model.filePicker = .attach(reference.id) }.disabled(model.working)
            AddToCollectionMenu(model: model, referenceIDs: [reference.id], existingIDs: existingCollectionIDs)
                .labelStyle(.titleOnly)
            ReferenceRemovalMenu(model: model, references: [reference], scope: scope)
        } else {
            Button("Restore") { model.restore(reference) }.disabled(model.working)
            Button("Move to macOS Trash…", role: .destructive) { model.confirmation = .purge(reference) }
                .disabled(model.working)
        }
    }

    private var existingCollectionIDs: Set<UUID> {
        var ids = Set<UUID>()
        if let details = model.details, details.reference.id == reference.id {
            ids = details.collectionIDs
        }
        if let collectionID = scope.collectionID { ids.insert(collectionID) }
        return ids
    }
}

private struct ReferenceRemovalMenu: View {
    let model: LibraryWindowModel
    let references: [BibliographicReference]
    let scope: ReferenceScope

    var body: some View {
        if let collectionID = scope.collectionID,
           let collection = model.collections.first(where: { $0.id == collectionID }) {
            Button("Remove from Collection…") {
                model.requestConfirmation(.removeReferences(references, from: collection))
            }
            .disabled(model.working)
        }
        Button("Move to Trash…", role: .destructive) {
            model.requestConfirmation(.trashReferences(references))
        }
        .disabled(model.working)
    }
}

struct AddToCollectionMenu: View {
    let model: LibraryWindowModel
    let referenceIDs: [UUID]
    let existingIDs: Set<UUID>

    var body: some View {
        let destinations = model.collections.filter { !existingIDs.contains($0.id) }
        Menu {
            ForEach(destinations) { collection in
                Button(collection.name) { model.addReferences(referenceIDs, to: collection.id) }
            }
        } label: {
            Label("Add to Collection", systemImage: "plus")
        }
        .disabled(model.working || destinations.isEmpty)
    }
}
