import AppKit
import SwiftUI
import TinyRefs
import UniformTypeIdentifiers

struct LibraryWindow: View {
    @Binding var location: LibraryWindowLocation
    @State private var model = LibraryWindowModel()

    var body: some View {
        Group {
            if model.store != nil {
                LibraryBrowser(model: model)
                    .disabled(model.opening)
            } else if let error = model.startupError {
                ContentUnavailableView {
                    Label("Couldn’t Open Library", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(error)
                } actions: {
                    Button("Try Again") { Task { await openLocation() } }
                }
            } else {
                ProgressView("Opening Library…")
            }
        }
        .focusedSceneValue(\.libraryWindow, model)
        .task { await openLocation() }
        .onChange(of: model.libraryDirectory) { _, directory in
            guard let directory, directory != location.url || location.createsIfMissing else { return }
            location = LibraryWindowLocation(id: location.id, url: directory)
        }
        .alert(model.notice?.title ?? "TinyRefs", isPresented: Binding(
            get: { model.notice != nil }, set: { if !$0 { model.notice = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.notice?.message ?? "")
        }
    }

    private func openLocation() async {
        guard model.store == nil else { return }
        await model.openLibrary(at: location.url, createIfMissing: location.createsIfMissing)
    }
}

private struct LibraryBrowser: View {
    @Bindable var model: LibraryWindowModel
    @State private var pickingFiles = false
    @State private var pendingPicker: LibraryFilePicker?
    @State private var pendingBibliographyExport: (BibliographyExportSource, BibliographyExportFormat)?

    var body: some View {
        let query = model.tableQuery
        let details = model.detailsRequest
        NavigationSplitView(columnVisibility: visibility) {
            LibrarySidebar(model: model)
                .navigationSplitViewColumnWidth(min: 170, ideal: 215, max: 360)
        } detail: {
            ReferenceTable(model: model)
                .navigationTitle(model.title(for: model.tableScope))
                .navigationSubtitle(model.libraryDirectory?.lastPathComponent ?? "")
        }
        .inspector(isPresented: $model.showsInspector) {
            ReferenceInspector(model: model)
                .inspectorColumnWidth(min: 260, ideal: 320, max: 480)
                .toolbar {
                    ToolbarSpacer(.flexible)
                    ToolbarItem {
                        let title = model.showsInspector ? "Hide Inspector" : "Show Inspector"
                        Button(title, systemImage: "sidebar.right") { model.showsInspector.toggle() }
                            .labelStyle(.iconOnly)
                            .help(title)
                    }
                }
        }
        .toolbar { toolbar }
        .task(id: model.revision) { await model.loadCollections() }
        .task(id: query) { await model.loadTable(query) }
        .task(id: details) { await model.loadDetails(details) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.revision += 1
        }
        .onChange(of: model.filePicker) { _, choice in
            guard let choice else { return }
            if case .importBibliography = choice {
                let application = NSApplication.shared
                let window = application.keyWindow ?? application.mainWindow
                Task { await chooseBibliographies(for: choice, in: window) }
            } else {
                model.filePicker = nil
                pendingPicker = choice
                pickingFiles = true
            }
        }
        .fileImporter(
            isPresented: $pickingFiles,
            allowedContentTypes: pendingPicker?.types ?? [.item],
            allowsMultipleSelection: true
        ) { result in
            do {
                let urls = try result.get()
                if let pendingPicker { model.handleFiles(urls, for: pendingPicker) }
            } catch { model.report(error) }
        }
        .sheet(item: $model.editor) { editor in
            LibraryEditorSheet(model: model, editor: editor)
        }
        .sheet(item: $model.bibliographyImport) { draft in
            BibliographyImportSheet(model: model, draft: draft)
        }
        .sheet(item: $model.bibliographyExportOptions, onDismiss: openBibliographySavePanel) { options in
            BibliographyExportScopeSheet(options: options) { source, format in
                pendingBibliographyExport = (source, format)
            }
        }
        .alert(model.confirmation?.title ?? "Confirm", isPresented: Binding(
            get: { model.confirmation != nil }, set: { if !$0 { model.confirmation = nil } }
        ), presenting: model.confirmation) { confirmation in
            Button(confirmation.action, role: confirmation.isDestructive ? .destructive : nil) {
                model.confirm(confirmation)
            }
            Button("Cancel", role: .cancel) {}
        } message: { confirmation in
            Text(confirmation.detail)
        }
    }

    private func openBibliographySavePanel() {
        guard let (source, format) = pendingBibliographyExport else { return }
        pendingBibliographyExport = nil
        Task { model.showBibliographySavePanel(for: source, format: format) }
    }

    private func chooseBibliographies(for picker: LibraryFilePicker, in window: NSWindow?) async {
        guard model.filePicker == picker else { return }
        let panel = NSOpenPanel()
        panel.title = "Import"
        panel.prompt = "Import"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = picker.types
        let response: NSApplication.ModalResponse
        if let window {
            response = await panel.beginSheetModal(for: window)
        } else {
            response = await panel.begin()
        }
        model.filePicker = nil
        guard response == .OK else { return }
        model.handleFiles(panel.urls, for: picker)
    }

    private var visibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { model.showsNavigator ? .all : .detailOnly },
            set: { model.showsNavigator = $0 != .detailOnly }
        )
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItemGroup {
            Button("New Reference", systemImage: "plus") { model.editor = .newReference() }
                .help("New Reference")
                .disabled(model.working)
            Button("Import Bibliography", systemImage: "square.and.arrow.down") {
                model.requestBibliographyFileImport()
            }
            .help("Import Bibliography")
            .disabled(!model.canImportBibliographyFromFile)
            Button("Export…", systemImage: "square.and.arrow.up") {
                model.showBibliographyExporter()
            }
            .help("Export")
            .disabled(!model.canExportBibliography)
        }

        ToolbarItem {
            ReferenceToolbarSearch(text: $model.tableSearch, focusRequest: model.referenceSearchRequest)
        }
        .sharedBackgroundVisibility(.hidden)
    }
}

private struct ReferenceToolbarSearch: View {
    @Binding var text: String
    let focusRequest: Int
    @State private var showsSearch = false
    @State private var reservesSearchWidth = false
    @State private var inputFocusRequest = 0
    @State private var searchHasFocus = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let buttonSize: CGFloat = 32
        let expandedWidth: CGFloat = 185

        return HStack(spacing: 0) {
            if showsSearch {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .frame(width: buttonSize)
                    .accessibilityHidden(true)
            } else {
                Button(action: showSearch) {
                    Image(systemName: "magnifyingglass")
                        .frame(width: buttonSize, height: buttonSize)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search References")
                .help("Search References")
            }

            searchField
                .frame(width: expandedWidth - buttonSize)
                .opacity(showsSearch ? 1 : 0)
                .disabled(!showsSearch)
                .accessibilityHidden(!showsSearch)
        }
        .frame(width: showsSearch ? expandedWidth : buttonSize, height: buttonSize, alignment: .leading)
        .clipped()
        .glassEffect(.regular.interactive(), in: .capsule)
        .overlay {
            Capsule()
                .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                .opacity(showsSearch && searchHasFocus ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .frame(width: reservesSearchWidth ? expandedWidth : buttonSize, height: buttonSize, alignment: .trailing)
        .onChange(of: focusRequest) { _, _ in showSearch() }
    }

    private var searchField: some View {
        HStack(spacing: 0) {
            ToolbarSearchField(
                text: $text, isEnabled: showsSearch, focusRequest: inputFocusRequest,
                onFocusChange: { focused in
                    searchHasFocus = focused
                    if !focused, text.isEmpty { hideSearch() }
                },
                onEscape: {
                    text = ""
                    hideSearch()
                }
            )
            if !text.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    text = ""
                    inputFocusRequest += 1
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.leading, 6)
            }
        }
        .padding(.trailing, 10)
    }

    private var searchAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.28)
    }

    private func showSearch() {
        // Give the capsule space to grow before the toolbar clips it to the item's width.
        reservesSearchWidth = true
        withAnimation(searchAnimation) { showsSearch = true }
        inputFocusRequest += 1
    }

    private func hideSearch() {
        guard showsSearch else { return }
        withAnimation(searchAnimation) {
            showsSearch = false
            searchHasFocus = false
        } completion: {
            if !showsSearch { reservesSearchWidth = false }
        }
    }
}

private struct ToolbarSearchField: NSViewRepresentable {
    @Binding var text: String
    let isEnabled: Bool
    let focusRequest: Int
    let onFocusChange: (Bool) -> Void
    let onEscape: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "Search References"
        field.setAccessibilityLabel("Search References")
        field.isEditable = true
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.maximumNumberOfLines = 1
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        let needsFocus = focusRequest != coordinator.field.focusRequest
        coordinator.field = self
        field.isEnabled = isEnabled
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.string = text
        }
        if needsFocus, isEnabled {
            Task { @MainActor [weak field, weak coordinator] in
                guard let field, field.isEnabled, let coordinator, coordinator.field.focusRequest == focusRequest,
                      field.window?.makeFirstResponder(field) == true else { return }
                coordinator.field.onFocusChange(true)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: ToolbarSearchField

        init(field: ToolbarSearchField) { self.field = field }

        func controlTextDidChange(_ notification: Notification) {
            if let input = notification.object as? NSTextField { field.text = input.stringValue }
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            field.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let input = notification.object as? NSTextField else { return }
            Task { @MainActor [weak self, weak input] in
                guard let input, input.isEnabled, input.currentEditor() == nil else { return }
                self?.field.onFocusChange(false)
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)) else { return false }
            field.onEscape()
            control.window?.makeFirstResponder(nil)
            return true
        }
    }
}

extension LibraryWindowModel {
    func title(for scope: ReferenceScope) -> String {
        switch scope {
        case .library: "Library"
        case .unfiled: "Unfiled Items"
        case .trash: "Trash"
        case .collection(let id): collections.first(where: { $0.id == id })?.name ?? "Collection"
        }
    }
}

private struct LibraryWindowKey: FocusedValueKey {
    typealias Value = LibraryWindowModel
}

extension FocusedValues {
    var libraryWindow: LibraryWindowModel? {
        get { self[LibraryWindowKey.self] }
        set { self[LibraryWindowKey.self] = newValue }
    }
}

struct LibraryCommands: Commands {
    @FocusedValue(\.libraryWindow) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About TinyRefs") {
                let layout = NSMutableParagraphStyle()
                layout.alignment = .center
                let introduction = NSAttributedString(
                    string: "A lightweight reference manager for macOS.",
                    attributes: [.paragraphStyle: layout, .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
                                 .foregroundColor: NSColor.labelColor]
                )
                NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: introduction])
            }
        }
        CommandGroup(after: .newItem) {
            Button("New Reference…", systemImage: "plus") { model?.editor = .newReference() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model == nil || model?.working == true)
            Button("New Collection…", systemImage: "folder.badge.plus") {
                model?.editor = .newCollection(model?.tableScope.collectionID)
            }
            .disabled(model == nil || model?.working == true)
            Button("New Library…", systemImage: "books.vertical", action: createLibrary)
            Divider()
            Button("Open Library…", systemImage: "folder") { chooseLibrary(inNewWindow: false) }
                .keyboardShortcut("o", modifiers: .command)
                .disabled(model?.canOpenLibrary == false)
            Button("Open Library in New Window…", systemImage: "macwindow") { chooseLibrary(inNewWindow: true) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
            Divider()
            Button("Back Up Library…", systemImage: "externaldrive", action: backupLibrary)
                .disabled(model?.canBackUpLibrary != true)
        }
        CommandGroup(after: .importExport) {
            Button("Import…", systemImage: "square.and.arrow.down") {
                model?.requestBibliographyFileImport()
            }
            .keyboardShortcut("i", modifiers: .command)
            .disabled(model?.canImportBibliographyFromFile != true)
            Button("Import from Clipboard…", systemImage: "clipboard") {
                model?.importFromClipboard()
            }
            .keyboardShortcut("i", modifiers: [.command, .shift])
            .disabled(model?.canImportFromClipboard != true)
            Button("Export…", systemImage: "square.and.arrow.up") {
                model?.showBibliographyExporter()
            }
            .disabled(model?.canExportBibliography != true)
        }
        CommandGroup(after: .sidebar) {
            Button(model?.showsNavigator == true ? "Hide Navigator" : "Show Navigator") {
                model?.showsNavigator.toggle()
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(model == nil)
            Button(model?.showsInspector == true ? "Hide Inspector" : "Show Inspector") {
                model?.showsInspector.toggle()
            }
            .keyboardShortcut("i", modifiers: [.command, .option])
            .disabled(model == nil)
            Divider()
            Button("Search References") { model?.referenceSearchRequest += 1 }
                .keyboardShortcut("f", modifiers: .command)
                .disabled(model == nil)
        }
        CommandGroup(after: .pasteboard) {
            Button("Copy Citation Key") {
                if let model, let reference = model.selectedReference { model.copyCitationKey(reference) }
            }
            .keyboardShortcut("c", modifiers: [.command, .option])
            .disabled(model?.selectedReference == nil)
            let references = model?.selectedReferences ?? []
            Button("Copy Bibliography") { model?.copyBibliography(references) }
                .keyboardShortcut("b", modifiers: [.command, .option])
                .disabled(references.isEmpty)
        }
    }

    private func chooseLibrary(inNewWindow: Bool) {
        let currentWindow = model
        let panel = NSOpenPanel()
        panel.title = "Open Library"
        panel.message = "Choose a TinyRefs library folder or its library.sqlite file."
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [UTType(filenameExtension: "sqlite") ?? .data]
        panel.directoryURL = currentWindow?.libraryDirectory
        guard panel.runModal() == .OK, let url = panel.url else { return }

        if let currentWindow, !inNewWindow {
            Task { await currentWindow.openLibrary(at: url) }
        } else {
            openWindow(value: LibraryWindowLocation(url: url))
        }
    }

    private func createLibrary() {
        guard let directory = chooseNewFolder(
            title: "New Library", message: "Choose where to create the new library folder.",
            prompt: "Create", nameLabel: "Library Name", defaultName: "Untitled Library"
        ) else { return }
        Task {
            do {
                _ = try await Task.detached { try SQLiteLibrary.create(at: directory) }.value
                openWindow(value: LibraryWindowLocation(url: directory))
            } catch {
                NSAlert(error: error).runModal()
            }
        }
    }

    private func backupLibrary() {
        guard let model, model.canBackUpLibrary else { return }
        let libraryName = model.libraryDirectory?.lastPathComponent ?? "TinyRefs"
        guard let directory = chooseNewFolder(
            title: "Back Up Library", message: "Choose where to save a copy of this library and its attachments.",
            prompt: "Back Up", nameLabel: "Backup Name", defaultName: "\(libraryName) Backup"
        ) else { return }
        Task { await model.backupLibrary(to: directory) }
    }

    private func chooseNewFolder(
        title: String, message: String, prompt: String, nameLabel: String, defaultName: String
    ) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.message = message
        panel.prompt = prompt
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = model?.libraryDirectory?.deletingLastPathComponent()

        let label = NSTextField(labelWithString: nameLabel)
        let nameField = NSTextField(string: defaultName)
        nameField.setAccessibilityLabel(nameLabel)
        nameField.widthAnchor.constraint(greaterThanOrEqualToConstant: 240).isActive = true
        let accessory = NSStackView(views: [label, nameField])
        accessory.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        panel.accessoryView = accessory
        panel.isAccessoryViewDisclosed = true
        guard panel.runModal() == .OK, let parent = panel.url else { return nil }

        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..",
              name.rangeOfCharacter(from: CharacterSet(charactersIn: "/:\0")) == nil else {
            NSAlert(error: WindowError.invalidLibraryName).runModal()
            return nil
        }
        return parent.appendingPathComponent(name, isDirectory: true)
    }
}
