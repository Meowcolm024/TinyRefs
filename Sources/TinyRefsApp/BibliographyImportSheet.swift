import SwiftUI
import TinyRefs

struct BibliographyImportSheet: View {
    let model: LibraryWindowModel
    @Bindable var draft: BibliographyImport
    @State private var selection: Int?
    @State private var incomingSelection: Int?

    private var group: BibliographyImport.Group? {
        draft.groups.first { $0.id == selection } ?? draft.groups.first
    }

    var body: some View {
        let issues = draft.issues
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Resolve Citation Keys").font(.headline)
                Text("Choose how to resolve each conflicting entry.")
                    .foregroundStyle(.secondary)
            }
            HSplitView {
                List(draft.groups, selection: $selection) { group in
                    HStack {
                        Text(group.key).monospaced().lineLimit(1)
                            .help(group.key)
                        Spacer(minLength: 4)
                        if group.indices.contains(where: { issues[$0] != nil }) {
                            Image(systemName: "exclamationmark.circle")
                                .accessibilityLabel("Needs attention")
                        }
                    }
                    .tag(group.id)
                }
                .listStyle(.sidebar)
                .accessibilityLabel("Conflicting citation keys")
                .frame(minWidth: 150, idealWidth: 176, maxWidth: 230)

                if let group {
                    ScrollView {
                        detail(group, issues: issues)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(minWidth: 410, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay {
                RoundedRectangle(cornerRadius: 6).strokeBorder(.separator)
                    .allowsHitTesting(false)
            }
            .disabled(model.working)
            if let error = draft.error {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                if model.working {
                    ProgressView().controlSize(.small).accessibilityLabel("Importing")
                }
                Text(draft.importCount == 1 ? "1 reference to import" : "\(draft.importCount) references to import")
                    .foregroundStyle(.secondary)
                EditorButtons(action: draft.importCount == 0 ? "Done" : "Import",
                              working: model.working, enabled: issues.isEmpty) {
                    Task { await model.finishBibliographyImport(draft) }
                }
            }
        }
        .padding(18)
        .frame(width: 690, height: 410)
        .interactiveDismissDisabled(model.working)
        .onAppear { selection = draft.groups.first?.id }
        .onChange(of: selection) { incomingSelection = nil }
        .onChange(of: draft.groups.map(\.id)) {
            if !draft.groups.contains(where: { $0.id == selection }) {
                selection = draft.groups.first?.id
            }
        }
    }

    private func detail(_ group: BibliographyImport.Group, issues: [Int: String]) -> some View {
        let index = incomingSelection.flatMap { group.indices.contains($0) ? $0 : nil } ?? group.id
        let entry = draft.entries[index]
        let resolution = draft.resolution(at: index)

        return VStack(alignment: .leading, spacing: 12) {
            Text(group.key).font(.headline.monospaced()).textSelection(.enabled)
            if group.indices.count > 1 {
                Picker("Incoming Entry", selection: Binding(
                    get: { index }, set: { incomingSelection = $0 }
                )) {
                    ForEach(group.indices, id: \.self) { index in
                        let candidate = draft.entries[index]
                        Text("\(candidate.source), entry \(candidate.number)").tag(index)
                    }
                }
            }
            HStack(alignment: .top, spacing: 8) {
                if let existing = group.existing {
                    preview(existing.reference.trashedAt == nil ? "In Library" : "In Trash",
                            metadata: existing.reference.metadata, fields: existing.structured)
                } else if let other = group.indices.first(where: { $0 != index }) {
                    preview("Also Incoming", metadata: draft.entries[other].metadata, fields: draft.previews[other])
                }
                preview("Incoming", metadata: entry.metadata, fields: draft.previews[index])
            }
            Divider()
            Picker("Action", selection: Binding(
                get: { resolution },
                set: { draft.resolve($0, at: index, existing: group.existing?.reference) }
            )) {
                Text("Rename Incoming").tag(BibliographyImport.Resolution.rename)
                if group.existing != nil {
                    Text("Overwrite Existing").tag(BibliographyImport.Resolution.overwrite)
                }
                Text("Skip Incoming").tag(BibliographyImport.Resolution.skip)
            }
            if resolution == .rename {
                LabeledContent("Citation Key") {
                    TextField("Citation Key", text: Binding(
                        get: { draft.key(at: index) }, set: { draft.keys[index] = $0 }
                    ))
                    .labelsHidden()
                    .font(.body.monospaced())
                    .textFieldStyle(.roundedBorder)
                }
            } else if resolution == .overwrite {
                if group.existing?.reference.trashedAt != nil {
                    Text("The updated reference will stay in Trash.")
                        .foregroundStyle(.secondary)
                }
                if draft.archive != nil {
                    let merge = !draft.replacingAttachments.contains(index)
                    Toggle("Merge Attachments", isOn: Binding(
                        get: { merge },
                        set: { value in
                            if value { draft.replacingAttachments.remove(index) }
                            else { draft.replacingAttachments.insert(index) }
                        }
                    ))
                    .toggleStyle(.checkbox)
                    if !merge {
                        Text("The incoming attachments will replace all existing attachments.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            if let issue = issues[index] {
                Text(issue).font(.callout).foregroundStyle(.red)
            }
        }
    }

    private func preview(
        _ heading: String, metadata: ReferenceMetadata, fields: StructuredBibliographyFields?
    ) -> some View {
        let authors = fields?.authors.map(\.displayName).joined(separator: ", ") ?? ""
        let typeAndDate = [metadata.entryType, fields?.date?.text ?? ""].filter { !$0.isEmpty }
        return GroupBox(heading) {
            VStack(alignment: .leading, spacing: 3) {
                Text(fields?.title ?? "Untitled").fontWeight(.medium).lineLimit(3)
                if !authors.isEmpty { Text(authors).lineLimit(2) }
                Text(typeAndDate.joined(separator: " · ")).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
        }
    }
}
