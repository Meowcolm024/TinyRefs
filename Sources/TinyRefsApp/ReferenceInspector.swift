import SwiftUI
import TinyRefs

struct ReferenceInspector: View {
    let model: LibraryWindowModel

    private static let commonFieldLabels = [
        ("journaltitle", "Journal"),
        ("journal", "Journal"),
        ("booktitle", "Book Title"),
        ("publisher", "Publisher"),
        ("series", "Series"),
        ("edition", "Edition"),
        ("volume", "Volume"),
        ("number", "Number"),
        ("issue", "Issue"),
        ("issue_date", "Issue Date"),
        ("articleno", "Article Number"),
        ("chapter", "Chapter"),
        ("pages", "Pages"),
        ("numpages", "Page Count"),
        ("pagetotal", "Total Pages"),
        ("address", "Address"),
        ("location", "Location"),
        ("institution", "Institution"),
        ("school", "School"),
        ("organization", "Organization"),
        ("eventtitle", "Event Title"),
        ("venue", "Venue"),
        ("isbn", "ISBN"),
        ("issn", "ISSN"),
        ("language", "Language"),
        ("note", "Note"),
        ("abstract", "Abstract"),
    ]

    var body: some View {
        let row = model.selectedRow
        let reference = row?.reference
        VStack(spacing: 0) {
            if let row {
                InspectorTitle(title: row.title)
                    .id(row.id)
                ScrollView {
                    VStack(alignment: .leading, spacing: 19) {
                        actions(for: row.reference)
                        Divider()
                        metadata(for: row)
                        if let details = model.details, details.reference.id == row.id {
                            Divider()
                            collections(for: details)
                            Divider()
                            attachments(for: details)
                        }
                    }
                    .padding([.horizontal, .bottom], 16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .accessibilityLabel("Reference Inspector")
            } else if model.tableSelection.count > 1 {
                ContentUnavailableView("\(model.tableSelection.count) References Selected", systemImage: "doc.on.doc")
                    .accessibilityLabel("Reference Inspector")
            } else {
                ContentUnavailableView("No Reference Selected", systemImage: "doc.text")
                    .accessibilityLabel("Reference Inspector")
            }
        }
        .modifier(FileDropHighlight(enabled: reference.map { $0.trashedAt == nil && !model.working } ?? false) { urls in
            guard let reference else { return false }
            return model.dropFiles(urls, on: reference)
        })
    }

    private func actions(for reference: BibliographicReference) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(reference.metadata.entryType)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            HStack {
                if reference.trashedAt == nil {
                    Button("Edit Reference…") { model.editor = .editReference(reference) }
                        .disabled(model.working)
                } else {
                    Button("Restore") { model.restore(reference) }
                        .disabled(model.working)
                }
                Menu {
                    ReferenceMenu(model: model, reference: reference, scope: model.tableScope)
                } label: {
                    Label("Reference Actions", systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
            }
        }
    }

    private func metadata(for row: ReferenceRow) -> some View {
        let parsed = row.structured
        let readable = [
            ("Editors", parsed.editors.map(\.displayName).joined(separator: "; ")),
            ("Publication Date", parsed.date?.text ?? ""),
            ("Event Date", parsed.eventDate?.text ?? ""),
            ("Original Date", parsed.originalDate?.text ?? ""),
            ("Access Date", parsed.accessDate?.text ?? ""),
            ("Keywords", parsed.keywords.joined(separator: ", ")),
        ].filter { !$0.1.isEmpty }

        return VStack(alignment: .leading, spacing: 10) {
            information("Citation Key", row.key, monospaced: true)
            if !parsed.authors.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Authors").font(.caption).foregroundStyle(.secondary)
                    ForEach(parsed.authors.indices, id: \.self) { index in
                        Text(parsed.authors[index].displayName)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .contain)
            }
            if let doi = parsed.doi {
                webLink("DOI", doi, destination: doiDestination(doi))
            }
            if let url = Self.additionalURL(in: parsed) {
                webLink("URL", url, destination: doiDestination(url) ?? webDestination(url))
            }
            ForEach(readable, id: \.0) { label, value in
                information(label, value)
            }
            ForEach(Self.plainFields(for: row), id: \.key) { field in
                information(field.label, field.value)
            }
        }
    }

    static func additionalURL(in parsed: StructuredBibliographyFields) -> String? {
        guard let url = parsed.url else { return nil }
        if let doi = parsed.doi, let destination = doiDestination(doi), doiDestination(url) == destination {
            return nil
        }
        return url
    }

    static func plainFields(for row: ReferenceRow) -> [(key: String, label: String, value: String)] {
        let parsed = row.structured
        var fields = row.reference.metadata.fields
        fields.merge(parsed.fieldTexts ?? [:]) { _, display in display }
        let represented = [
            ("title", parsed.title != nil), ("author", !parsed.authors.isEmpty),
            ("editor", !parsed.editors.isEmpty), ("keywords", !parsed.keywords.isEmpty),
            ("eventdate", parsed.eventDate != nil), ("origdate", parsed.originalDate != nil),
            ("urldate", parsed.accessDate != nil), ("doi", parsed.doi != nil), ("url", parsed.url != nil),
        ]
        for (key, shown) in represented where shown { fields[key] = nil }

        if let date = parsed.date { removeShownDateComponents(date, from: &fields) }
        if let journal = fields["journaltitle"], journal == fields["journal"] { fields["journal"] = nil }
        if let location = fields["location"], location == fields["address"] { fields["address"] = nil }

        let container = ["journaltitle", "journal", "booktitle"].first { !(fields[$0] ?? "").isEmpty }
        let common = Self.commonFieldLabels.compactMap { key, label -> (String, String, String)? in
            guard let value = fields.removeValue(forKey: key) else { return nil }
            return (key, key == container ? "Published In" : label, value)
        }
        let other = fields.sorted { $0.key < $1.key }.map { ($0.key, $0.key, $0.value) }
        return common + other
    }

    private static func removeShownDateComponents(
        _ date: StructuredBibliographyFields.PublicationDate, from fields: inout [String: String]
    ) {
        if fields["date"] == date.text { fields["date"] = nil }
        if fields["year"] == date.text { fields["year"] = nil }
        guard date.kind == .single, let start = date.start else { return }
        if fields["year"].flatMap(Int.init) == start.year { fields["year"] = nil }
        if let day = start.day, fields["day"].flatMap(Int.init) == day { fields["day"] = nil }

        if let month = start.month, let field = fields["month"] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.locale = Locale(identifier: "en_US_POSIX")
            let index = month - 1
            if Int(field) == month || [calendar.monthSymbols, calendar.shortMonthSymbols].contains(where: { names in
                names.indices.contains(index) && field.caseInsensitiveCompare(names[index]) == .orderedSame
            }) {
                fields["month"] = nil
            }
        }
    }

    private func webLink(_ label: String, _ value: String, destination: URL?) -> some View {
        Group {
            if let destination {
                VStack(alignment: .leading, spacing: 3) {
                    Text(label).font(.caption).foregroundStyle(.secondary)
                    Link(destination: destination) {
                        Text(value)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .environment(\.openURL, OpenURLAction { url in
                        model.confirmation = .openLink(url)
                        return .handled
                    })
                }
            } else {
                information(label, value)
            }
        }
    }

    private func information(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value)
                .font(monospaced ? .system(.body, design: .monospaced) : .body)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func collections(for details: LibraryWindowModel.Details) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Collections").font(.headline)
                Spacer()
                if details.reference.trashedAt == nil {
                    AddToCollectionMenu(
                        model: model, referenceIDs: [details.reference.id], existingIDs: details.collectionIDs
                    )
                    .labelStyle(.iconOnly)
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
            if details.collectionIDs.isEmpty {
                Text("Unfiled").foregroundStyle(.secondary)
            }
            ForEach(model.collections.filter { details.collectionIDs.contains($0.id) }) { collection in
                HStack {
                    Label(collection.name, systemImage: "folder")
                    Spacer()
                    if details.reference.trashedAt == nil {
                        Button("Remove from \(collection.name)…", systemImage: "minus.circle") {
                            model.requestConfirmation(.removeReferences([details.reference], from: collection))
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .help("Remove from Collection…")
                        .disabled(model.working)
                    }
                }
            }
        }
    }

    private func attachments(for details: LibraryWindowModel.Details) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Attachments").font(.headline)
                Spacer()
                if details.reference.trashedAt == nil {
                    Button("Add Attachment", systemImage: "plus") {
                        model.filePicker = .attach(details.reference.id)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Add Attachment")
                    .disabled(model.working)
                }
            }
            if details.attachments.isEmpty {
                Text("No attachments").foregroundStyle(.secondary)
            }
            ForEach(Array(details.attachments.enumerated()), id: \.element.id) { index, attachment in
                let openTitle = attachment.isPDF ? "Open in Preview" : "Open in Default App"
                HStack {
                    Button {
                        model.openAttachment(attachment)
                    } label: {
                        Label(attachment.originalFilename, systemImage: "doc")
                            .lineLimit(1)
                    }
                    .buttonStyle(.link)
                    .help(openTitle)
                    Spacer()
                    Menu {
                        Button(openTitle) { model.openAttachment(attachment) }
                        Button("Show in Finder") { model.showAttachmentInFinder(attachment) }
                        if details.reference.trashedAt == nil {
                            Button("Move Up") { model.moveAttachment(attachment, direction: .up) }
                                .disabled(model.working || index == 0)
                            Button("Move Down") { model.moveAttachment(attachment, direction: .down) }
                                .disabled(model.working || index + 1 == details.attachments.count)
                            Button("Reassign Attachment…") { model.editor = .reassign(attachment) }.disabled(model.working)
                            Button("Remove Attachment…", role: .destructive) { model.confirmation = .detach(attachment) }
                                .disabled(model.working)
                        }
                    } label: {
                        Label("Attachment Actions", systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }
        }
    }
}

private struct InspectorTitle: View {
    let title: String
    @State private var isExpanded = false
    @State private var collapsedHeight: CGFloat = 0
    @State private var fullHeight: CGFloat = 0

    private var canToggle: Bool { isExpanded || (collapsedHeight > 0 && fullHeight > collapsedHeight) }
    private var toggleLabel: String { isExpanded ? "Collapse Title" : "Show Full Title" }

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
    }

    private var content: some View {
        titleText(lineLimit: isExpanded ? nil : 2)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(alignment: .topLeading) {
                ZStack(alignment: .topLeading) {
                    titleText(lineLimit: 2)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { collapsedHeight = $0 }
                    titleText(lineLimit: nil)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { fullHeight = $0 }
                }
                .hidden()
                .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { toggle() })
            .accessibilityActions {
                if canToggle { Button(toggleLabel, action: toggle) }
            }
            .help(canToggle ? toggleLabel : title)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
    }

    private func titleText(lineLimit: Int?) -> some View {
        Text(title)
            .font(.title3.weight(.semibold))
            .lineLimit(lineLimit)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func toggle() {
        if canToggle { isExpanded.toggle() }
    }
}

private func webDestination(_ value: String) -> URL? {
    guard let components = URLComponents(string: value),
          let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
          let host = components.host, !host.isEmpty else { return nil }
    return components.url
}

private func doiDestination(_ value: String) -> URL? {
    let identifier = value.prefix(4).lowercased() == "doi:"
        ? value.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines)
        : value
    var resolver = URLComponents()
    resolver.scheme = "https"
    resolver.host = "doi.org"

    if let url = webDestination(identifier),
       let source = URLComponents(url: url, resolvingAgainstBaseURL: false),
       let host = source.host?.lowercased(), ["doi.org", "dx.doi.org", "www.doi.org"].contains(host) {
        resolver.percentEncodedPath = source.percentEncodedPath
        resolver.percentEncodedQuery = source.percentEncodedQuery
        resolver.percentEncodedFragment = source.percentEncodedFragment
        return resolver.url
    }

    let parts = identifier.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
    guard parts.count == 2, parts[0].hasPrefix("10."), parts[0].count > 3, !parts[1].isEmpty else { return nil }
    resolver.path = "/\(identifier)"
    return resolver.url
}
