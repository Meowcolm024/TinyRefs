import AppKit
import SwiftUI

struct BibliographyExportOptions: Identifiable {
    let id = UUID()
    let sources: [BibliographyExportSource]
    let initialIndex: Int
    let firstCollectionIndex: Int
}

extension LibraryWindowModel {
    func showBibliographyExporter(startingAt source: BibliographyExportSource? = nil) {
        guard canExportBibliography else { return }

        let initialSource = source ?? defaultBibliographyExportSource
        var sources: [BibliographyExportSource] = [.library, .unfiled]
        if case .selection = initialSource {
            sources.append(initialSource)
        } else {
            let selection = selectedReferences
            if !selection.isEmpty { sources.append(.selection(selection)) }
        }
        let firstCollectionIndex = sources.count
        sources.append(contentsOf: collections.map(BibliographyExportSource.collection))

        bibliographyExportOptions = BibliographyExportOptions(
            sources: sources, initialIndex: sources.firstIndex(of: initialSource) ?? 0,
            firstCollectionIndex: firstCollectionIndex
        )
    }

    func showBibliographySavePanel(for source: BibliographyExportSource, format: BibliographyExportFormat) {
        guard canExportBibliography else { return }
        let panel = NSSavePanel()
        panel.title = "Export"
        panel.prompt = "Export"
        panel.allowedContentTypes = [format.contentType]
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = source.filename(for: format)
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task { await exportBibliography(source, format: format, to: destination) }
    }
}

struct BibliographyExportScopeSheet: View {
    let options: BibliographyExportOptions
    let onContinue: (BibliographyExportSource, BibliographyExportFormat) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var selectedIndex: Int
    @State private var format: BibliographyExportFormat = .bibTeX

    init(
        options: BibliographyExportOptions,
        onContinue: @escaping (BibliographyExportSource, BibliographyExportFormat) -> Void
    ) {
        self.options = options
        self.onContinue = onContinue
        _selectedIndex = State(initialValue: options.initialIndex)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export").font(.headline)
            Picker("Scope", selection: $selectedIndex) {
                ForEach(options.sources.indices.prefix(options.firstCollectionIndex), id: \.self) { index in
                    Text(options.sources[index].title).tag(index)
                }
                if options.firstCollectionIndex < options.sources.count {
                    Section("Collections") {
                        ForEach(options.sources.indices.dropFirst(options.firstCollectionIndex), id: \.self) { index in
                            Text(options.sources[index].title).tag(index)
                        }
                    }
                }
            }
            .pickerStyle(.menu)
            Picker("Format", selection: $format) {
                ForEach(BibliographyExportFormat.allCases, id: \.self) { format in
                    Text(format.rawValue).tag(format)
                }
            }
            .pickerStyle(.menu)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Continue") {
                    onContinue(options.sources[selectedIndex], format)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 340)
    }
}
