# DESIGN.md

## Overview

A lightweight, native macOS reference manager inspired by Zotero. The application manages bibliographic references, imports and exports BibLaTeX files, and opens PDF attachments in Preview.

The design prioritizes simplicity, local storage, and integration with LaTeX workflows.

See the [implementation plan](IMPLEMENTATION_PLAN.md) for the build order and verification checks.

## Technology

- **SwiftUI:** Native macOS interface.
- **SwiftPM:** Build system and dependency management.
- **SQLite (GRDB):** Persistent reference metadata.
- **Rust (`biblatex` crate):** BibLaTeX parsing and serialization.
- **C ABI:** FFI between Swift and Rust.

SwiftPM builds the SwiftUI application and a `tinyrefs` command-line executable. The application is packaged as a macOS `.app` without an Xcode project. Both executables link the Rust library statically.

## Architecture

The application has three main layers:

1. **UI** uses SwiftUI views for browsing and editing references and managing attachments.
2. **Application:** A shared Swift library for reference management, persistence, attachments, and import/export. The SwiftUI application and CLI both call this layer.
3. **BibLaTeX bridge:** Rust library exposed through a small C ABI.

SQLite is the source of truth. BibLaTeX files are imported and exported rather than synchronized bidirectionally.

Rust handles only bibliography parsing and serialization. Swift handles all application state, persistence, and filesystem operations.

The shared library exposes asynchronous reference and collection protocols for use by the app, the CLI, and test doubles. The SQLite implementation uses GRDB migrations, records, and its query interface.

## Data Model

### SQLite records

| Table | Columns | Constraints |
| --- | --- | --- |
| `bibliographic_references` | `id`, `citation_key`, `entry_type`, `trashed_at` | `id` is the primary key. `citation_key` is unique across the library with `BINARY` collation. `trashed_at` is a nullable integer containing Unix seconds. |
| `reference_fields` | `reference_id`, `name`, `value` | Primary key `(reference_id, name)`. `reference_id` points to `bibliographic_references`. |
| `attachments` | `id`, `reference_id`, `relative_path`, `original_filename`, `position` | `id` is the primary key. `reference_id` points to `bibliographic_references`. `relative_path` is unique. `position` is an integer priority within a reference. |
| `collections` | `id`, `name`, `parent_id` | `id` is the primary key. Nonblank names are globally unique with `BINARY` collation. `parent_id` is a nullable reference to another collection. |
| `collection_memberships` | `collection_id`, `reference_id` | Primary key `(collection_id, reference_id)`. Both columns are foreign keys. |

Columns are `TEXT NOT NULL` unless specified otherwise. Swift generates stable UUIDs for references, attachments, and collections and stores them as lowercase UUID strings. Citation keys retain their spelling and case. Imports and edits use the database's exact key comparison when checking for conflicts. References in Trash continue to reserve their citation keys until removed from the library.

Enable foreign-key enforcement on every connection. Removing a reference or collection cascades to its dependent field, attachment, or membership rows. The collection parent relationship uses `ON DELETE SET NULL`. Index `attachments(reference_id)`, `collection_memberships(reference_id)`, and `collections(parent_id)` for lookups and deletes. [SQLite foreign key support](https://www.sqlite.org/foreignkeys.html)

A collection can have one parent. Moving a collection keeps its descendants and memberships, and the library checks the proposed ancestry in the same transaction as the move. Deleting a collection moves its immediate children to the top level and keeps their descendants and memberships.

### Built-in library views

**Library** shows active references, whose `trashed_at` is `NULL`. A collection view shows its active direct members. **Unfiled Items** shows active references with zero collection memberships. New references and imports without a collection appear there automatically, as do active references whose last membership is removed. **Trash** shows references with a `trashed_at` value. These views are derived from the database.

Moving a reference to Trash sets `trashed_at` and keeps its metadata, memberships, and attachments. Restoring it clears `trashed_at`, returning it to all surviving collections or to Unfiled Items if it has no memberships.

### Bibliographic fields

Store BibLaTeX entry types and field names as open-ended text with ASCII lowercase names. A reference can have zero or more fields. A missing field has no row, and an explicit empty value has a row with the BibLaTeX expression `{}`. Each `value` stores a self-contained BibLaTeX expression, such as `{Type checking in {System F$_{<:}$}}`, so that protected groups and TeX markup survive export. The reference list and inspector display metadata extracted by the Rust bridge. SQLite search continues to match stored field values and citation keys.

Validate citation keys, entry types, field names, and expressions for BibLaTeX syntax before saving. Save changes to a reference and its fields in one database transaction.

Fields such as `crossref` and `xdata` store BibLaTeX citation keys as part of their values. Those keys can refer to entries outside the library. When a citation key changes, users update any dependent BibLaTeX fields explicitly. The reference keeps its UUID, collection memberships, and attachments.

## Storage

The library consists of an SQLite database and a managed attachment directory.

```text
Library/
├── library.sqlite
├── .library.lock
├── .staging/
└── attachments/
    └── <attachment-uuid>/
        └── <original-filename>
```

The default library directory is `~/Library/Application Support/TinyRefs`. The app and CLI share that default. Each library directory holds its own database and attachment files.

Each attachment belongs to one reference, and a reference can have any number of attached regular files. The database stores the path relative to the library root and the original display filename. New copies use `attachments/<attachment-uuid>/<original-filename>`. Reassigning an attachment between active references updates its owner and preserves its UUID, managed path, and contents.

When adding a file, stage the copy inside the library, move it to its final path, and then commit the attachment row. When removing an attachment, commit the database deletion before removing its managed copy. Serialize attachment writes, trash actions, and recovery across processes with an exclusive macOS file lock. On reopening an existing library, remove abandoned staging files and unreferenced attachment directories in the managed layout. Keep records for missing files so callers can report them.

### Library backup

**File → Back Up Library…** saves a new library folder containing a SQLite snapshot and copies of its available managed attachments. The snapshot includes collections, memberships, and references in Trash. The backup holds the library file lock while taking the snapshot and copying attachments. TinyRefs reports any attachment files already missing from the source.

Choose an unused folder name outside the source library. TinyRefs publishes the folder after the database and attachment copies finish. **File → Open Library…** can open the backup as a separate library.

`tinyrefs backup <destination>` uses the same backup operation and prints the destination path. Use `--database` to select an existing source library. Missing attachment files produce warnings on stderr and the standalone copy is still saved.

TODO — Add a restore workflow that can overwrite an existing library or merge a backup into it.

### Moving an entry to macOS Trash

When the user chooses **Move to macOS Trash** for an entry in the library Trash, stage one recovery folder named `TinyRefs-<reference-uuid>`. Use the shared exporter to write the entry and all its fields to `reference.bib`. Copy each available managed file into `attachments/<attachment-uuid>/` under its original basename. Report attachments that were already missing.

Move the complete folder to macOS Trash with `FileManager.trashItem`. An export, copy, or trash operation error leaves the reference and its managed files in the library Trash. [Foundation trash API](https://developer.apple.com/documentation/foundation/filemanager/trashitem(at:resultingitemurl:))

After macOS accepts the folder, remove the reference row in a database transaction and then clean up the managed attachment directories. An interruption before the database commit leaves the reference and its files in the library Trash. A retry at that point may produce a second recovery folder. If interrupted after commit, library startup cleanup removes the unreferenced managed files.

## User Interface

Use a native macOS window with a unified toolbar, resizable split panes, and SF Symbols. Take layout cues from Xcode's navigator, editor, and inspector. The toolbar has independent show and hide buttons for the navigator on the left and inspector on the right. Both controls are also available in the **View** menu. [Apple's macOS toolbar guidance](https://developer.apple.com/design/human-interface-guidelines/toolbars) · [Xcode window layout](https://developer.apple.com/documentation/xcode/configuring-the-xcode-project-window)

| Pane | Purpose |
| --- | --- |
| Left navigator | Select **Library**, **Unfiled Items**, or **Trash** above the **Collections** section. Expand collections to see their subcollections. Create, rename, move, and delete collections here. |
| Center workspace | Browse and sort references in the current navigator selection. Select a row to show its details in the inspector. |
| Right inspector | View metadata, collection memberships, and attachments. Edit metadata and manage attachments for active references. |

Click the toolbar's magnifying glass or press **Command-F** to expand and focus **Search References**. Above the reference list, TinyRefs shows the number of results and the current scope. If there are no matches, use **Search Entire Library** to keep the same query and broaden its scope, or **Clear Search** to remove the query. Press **Escape** in the field to clear the filter and collapse search.

Each search word can match the citation key or a different bibliographic field. Exact citation key and DOI matches appear first in the default search order. Clicking a column header sorts by that column.

**Command-O** opens an existing library in the current window. **Command-Shift-O** opens it in a new window. Choose either the library folder or its `library.sqlite` file. TinyRefs creates the default library on first launch. Use **File → New Library** to choose a parent folder and name for a custom library. If that name is already in use at the chosen location, creation stops.

When macOS restores windows on relaunch, each library window reopens its own library. If there are no windows to restore, TinyRefs opens the default library. Closing the last window leaves TinyRefs running. Clicking its Dock icon then opens the default library.

Use **Export…** in the toolbar or the **File** menu to choose a scope and **BibTeX**, **JSON**, or **Apple Archive**. Click **Continue** to choose a destination in the standard macOS Save panel. **Library**, **Unfiled Items**, and collection exports include active references in the chosen scope, regardless of the current search. Collections export their direct members. **Selected References** is available when rows are selected. JSON uses the same metadata format as the CLI export.

Right-click a collection or selected references to open the same dialog with the scope preselected.

In **New Reference**, use **BibTeX** to paste or type a single entry, or use **Fields** to enter its citation key, entry type, and metadata in the reference editor. The new reference appears in **Unfiled Items**.

**File → Import from Clipboard…** (**Shift-Command-I**) opens **New Reference** with the clipboard text filled in on the **BibTeX** tab. Review the text and choose **Create** to save the reference.

**Edit Reference** presents a table of BibTeX fields with inline editing and controls to add or remove fields. Authors and keywords open in list editors. Use **Edit as BibTeX** from the field’s context menu to edit the full expression directly.

In either reference editor, choose a common entry type from the **Entry Type** dropdown or type a custom one.

In a collection, **Remove from Collection** removes the reference's membership.

Use **Move to Trash** on an active reference to send it to the library Trash. In that view, **Restore** returns the entry to the library. **Move to macOS Trash…** or **Command-Delete** on one selected reference opens a confirmation to export and remove it from the library.

### Drag and drop

| Dragged item | Drop target | Result |
| --- | --- | --- |
| BibTeX or BibLaTeX `.bib` files from Finder | **Library**, **Unfiled Items**, a collection, or the center reference list for any of those views | Run the shared importer. A drop on a collection adds the imported references to it. A drop on the center reference list uses the current navigator selection. |
| One TinyRefs Apple Archive or extracted export folder from Finder | **Library**, **Unfiled Items**, a collection, or anywhere in the center reference list for those views | Import the references, attachments, and collections from the manifest. A drop on a collection adds the imported references to it. A drop on the center reference list uses the current navigator selection. |
| Regular files from Finder | An active reference row in the center list or its attachment area in the inspector | Copy each file into the managed library and attach it to the target reference. The center list treats TinyRefs archives as imports. |
| Reference rows, including rows in Trash | A Finder folder | Export one UTF-8 BibLaTeX file per row, with a filename based on the citation key. |
| Reference rows, including rows in Trash | A text field or editor that accepts plain text | Insert the same BibLaTeX entry written to the `.bib` file, including custom fields. |
| Active reference rows | A collection in the navigator | Add the references to that collection while keeping their existing memberships. |
| Active reference rows | **Unfiled Items** | Ask for confirmation, then remove all collection memberships. |
| Active reference rows | **Trash** | Ask for confirmation, then move the references to the library Trash. |
| References in Trash | **Library** or a collection in the navigator | Restore the references and their existing memberships. A drop on a collection also adds them to that collection. |
| A collection | Another collection, **Library**, or the **Collections** header | Drop on a collection to nest it there. Drop on **Library** or **Collections** to move it to the top level. Its subcollections and reference memberships move with it. |

Highlight valid drop targets during a drag and show import or attachment errors in the window. **File > Import** adds references to the selected collection when applicable. Otherwise, imported references appear in Unfiled Items. **Add Attachment** in the inspector attaches a file to the selected active reference.

Each dragged row offers a temporary `.bib` file URL and UTF-8 plain text on the drag pasteboard. TinyRefs keeps the reference UUIDs, source library, and Trash state in memory, keyed by the temporary URL. A sidebar drop uses that URL to act on the original references. A file copied to Finder has its own URL, so dropping it back onto a collection follows the normal bibliography import and conflict-review workflow.

### Attachment order and opening files

In the inspector, use **Move Up** or **Move Down** in an attachment’s menu to set its priority. Existing libraries keep their filename order until reordered. Newly added or reassigned attachments go last.

A paperclip in the reference list indicates that at least one attachment is available to open. Press **Space** with one reference selected to Quick Look the first available attachment in the saved order. Double-click a reference row or choose **Open Attachment in Default App** to open that same file in its default macOS application. When there are no available files, double-click shows the inspector.

Opening an attachment from the inspector sends PDFs to Preview and other files to their default macOS applications. **Show in Finder** selects the managed copy. TinyRefs reports missing files for either action.

## Import and Export

The Rust bridge exposes four operations:

- **Import:** Parse BibLaTeX text into reference data.
- **Export:** Serialize reference data into BibLaTeX text.
- **Describe:** Extract structured metadata from stored field expressions for display and JSON export.
- **List items:** Split an author or keyword expression into editable items while preserving protected groups.

The bridge exchanges entry types, citation keys, and field expressions as UTF-8 JSON. Swift owns library IDs, collections, and managed attachments. The Rust bridge provides explicit memory ownership and structured error reporting.

Import and describe add a `structured` object containing author and editor name parts, keyword strings, readable field values, publication information, and available dates. An individual date has a display string and parsed year, month, and day components where available. Ranges can have two endpoints or an open end. Unrecognized dates remain available as display text. Structured values are derived on demand from fields in SQLite, so edits and existing libraries use the same extraction path.

Import uses the crate's raw entry representation to preserve explicitly supplied fields. Expand file-local string macros into self-contained expressions, and report unresolved macros as import errors. Preserve link fields such as `crossref` and `xdata` because the crate's high-level parser resolves inheritance and drops `xdata`. [Rust `biblatex` parser source](https://github.com/typst/biblatex/blob/main/src/lib.rs)

Import each file in a single database transaction, including memberships when the import targets a collection. A malformed entry, duplicate field name after normalization, or duplicate citation key within the file or library fails the import without changing the library. Successful imports assign new UUIDs. Reference creation and editing reuse the serializer's BibLaTeX validation. Export produces canonical BibLaTeX with both known and unknown fields, and the same serializer can write a single reference for recovery. The round-trip guarantee covers entry data and value semantics. Formatting, comments, and standalone directives are outside that guarantee.

Automatic export to a configured `.bib` file may be added later.

### Apple Archive exchange format

TinyRefs writes an LZFSE-compressed Apple Archive (`.aar`). Its contents are an ordinary directory with a required `manifest.json` at the root. Each exported reference gets a folder named after its citation key, a UTF-8 `.bib` file containing one entry, and its available attachments. For example:

```text
manifest.json
Knuth1973/
  Knuth1973.bib
  paper.pdf
  paper (2).pdf
  note.txt
```

Keep filenames readable. Replace path separators and control characters when forming exported names, and shorten overly long names. Treat case and canonically equivalent Unicode names as collisions. Reserve the original candidate names and the bibliography filename before choosing numbered suffixes. Use `name (2).ext`, `name (3).ext`, and so on, skipping any name already reserved. Apply the same collision rule to reference folders, with `manifest.json` reserved at the root. The citation key in the bibliography and the original attachment filename in the manifest retain their original spelling.

#### Manifest v1

```json
{
  "format": "tinyrefs-export",
  "schema_version": 1,
  "references": [
    {
      "bib": "Knuth1973/Knuth1973.bib",
      "attachments": [
        { "file": "paper.pdf", "original_filename": "paper.pdf" },
        { "file": "paper (2).pdf", "original_filename": "paper.pdf" }
      ],
      "collection_ids": ["reading-list"]
    }
  ],
  "collections": [
    { "id": "reading-list", "name": "Reading List", "parent_id": null }
  ]
}
```

- The integer `schema_version` is independent of the app version, SQLite migrations, and archive compression. Readers ignore unknown JSON properties. Bump the version for new required fields or changed semantics. Readers reject unsupported versions.
- Each `bib` path is relative to the root and has exactly two components. Each attachment `file` is a basename relative to its reference folder. Attachment order is the array order. A null `file` records a file already missing at export. Export and import warn about these records.
- Collection IDs identify collections within the manifest. `collection_ids` lists a reference’s direct memberships, and `parent_id` identifies a parent collection or is null. The arrays are empty when there are no records. Archives carry the same fields as an ordinary BibLaTeX export, including citation keys and custom fields.
- Library export includes all active references and the full collection tree, including empty collections. A collection export includes its active direct members, the chosen collection, and its ancestors. Selected references carry their memberships and the ancestors needed to recreate the hierarchy. Unfiled Items carries no collections.

Use **File → Import…** for BibTeX files, an `.aar` archive, or an extracted export directory. TinyRefs identifies the format from the selected path. Select one archive or directory per import, or select multiple BibTeX files. The manifest identifies the bibliography and attachment files inside an archive or directory. The importer validates the declared files, rejects duplicate or unsafe paths and links, and checks that collection memberships resolve and the collection tree has no cycles. Extra files in an extracted directory are ignored. TinyRefs creates local reference and attachment IDs and reuses collections with the same name and parent. A same-named collection under a different parent stops the import. If the current scope is a collection, the imported references also become members of it.

Duplicate citation keys open the regular import conflict window. Renaming or skipping a reference in the window also applies to its attachments and memberships. **Overwrite Existing** replaces the stored bibliographic metadata and preserves the reference ID, Trash state, and existing collection memberships. Archive overwrites append the incoming attachments in archive order by default. Clear **Merge Attachments** to replace the existing attachment set, including when the archive contains zero attachments. BibTeX overwrites keep existing attachments. If the target’s metadata changes during review, the conflict is presented again before overwriting.

The CLI reports conflicts and exits before writing the batch. Archive export stages the output and publishes it atomically to a new `.aar` file. Import commits references, attachments, and memberships as a batch, and cleans up copied files on failure. Replaced attachment files are removed after the transaction commits.

## Command-line Interface

`tinyrefs` uses Swift Argument Parser and calls the shared library operations. Use `--database <directory>` before a storage command or with its options to select the library directory. The path may be absolute or relative to the current working directory. Most commands create `library.sqlite` and `attachments/` in that directory if needed. `backup` requires an existing library. Omit the option to use `~/Library/Application Support/TinyRefs`. Commands write results to stdout and report errors on stderr with a nonzero exit status.

Commands identify references and attachments by UUID. Collection commands use exact, case-sensitive names. Quote names and paths that contain spaces.

### References and BibLaTeX

| Command | Behavior |
| --- | --- |
| `import <file> [--collection <name>]` | Import a `.bib` file or use `-` for stdin. Import the entire input in one transaction and print one new reference UUID per line. |
| `import --json <file> [--collection <name>]` | Import reference metadata in the format produced by `export --json`. Use `-` for stdin. |
| `import --preview [--json] <file>` | Print a JSON preview of BibLaTeX or JSON input without opening the library. Use `-` for stdin. |
| `import <archive.aar or extracted directory>` | Import references, attachment files, and collection memberships from a TinyRefs export. |
| `export [<file>] [--collection <name> or --ids-from <file>]` | Export active references as BibLaTeX. Print to stdout when the destination is omitted or is `-`. Write named destinations atomically. |
| `export --json` | Apply the same selection and destination options and emit the metadata JSON format used by the import preview. |
| `export --archive <file.aar> [--collection <name> or --ids-from <file>]` | Export a selection with its attachments and manifest as a new Apple Archive file. |
| `query [<text>]` | List references or search by citation key and bibliographic fields. Print tab-separated UUID, citation key, entry type, and title when available. |
| `query --ids [<text>]` | Print one lowercase reference UUID per line. |
| `query --json [<text>]` | Print an array with `id`, `citation_key`, and `entry_type` per reference. Optional `title` is the stored BibLaTeX expression. Optional `trashed_at` is an ISO 8601 timestamp. |
| `show <uuid>` | Print the reference's metadata, collections, and attachments as JSON, including attachment UUIDs. |
| `key <uuid>` | Print the citation key on its own for scripting or copying. |
| `create <key> <type> [--field <name=value>]` | Create a reference and print its UUID. |
| `edit <uuid> [--key <key>] [--type <type>] [--field <name=value>] [--unset-field <name>]` | Update the citation key, entry type, or fields of an active reference. |

`query` defaults to active references across the library. Pass one of `--collection <name>`, `--unfiled`, or `--trash` to choose a scope. `show` accepts active and trashed references. Repeat `--field` or `--unset-field` to edit multiple fields. Field values are BibLaTeX expressions such as `--field 'title={Linear Haskell}'`. When an edit names the same field in both options, the assignment takes precedence.

Use `--ids-from <file>` or `--ids-from -` to read a UTF-8 list with one UUID per line. Blank lines are ignored and duplicates use their first occurrence. An empty list selects zero references. A malformed, missing, or trashed reference ID fails the command. Selected exports follow input order. `collection add` applies the batch in one transaction.

### Attachments

| Command | Behavior |
| --- | --- |
| `attach <uuid> <file>` | Copy a regular file into the managed library for an active reference and print the attachment UUID. |
| `detach <attachment-uuid>` | Remove the attachment from its active reference and clean up the managed file. |
| `reassign <attachment-uuid> <uuid>` | Move the attachment to another active reference while preserving the file and attachment UUID. |
| `open <uuid> [--attachment <attachment-uuid>]` | Open the first available file in priority order or the specified attachment in its default macOS application. |

### Collections

| Command | Behavior |
| --- | --- |
| `collection list` | List collections as JSON with names, IDs, and parent IDs for nested collections. |
| `collection create <name> [--parent <name>]` | Create a named collection, optionally under a parent. |
| `collection rename <name> <new-name>` | Rename a collection while keeping its memberships. |
| `collection move <name> [--parent <name>]` | Move a collection under a parent or to the top level when the parent is omitted. |
| `collection delete <name>` | Delete the collection and its memberships. Its children move to the top level. |
| `collection add <name> <uuid>` | Ensure an active reference belongs to the collection. |
| `collection add <name> --ids-from <file>` | Add all supplied active references in one transaction. Use `-` for stdin. |
| `collection remove <name> <uuid>` | Remove an active reference's membership in the collection. |

### Trash

| Command | Behavior |
| --- | --- |
| `trash <uuid>` | Move an active reference to the library Trash. |
| `restore <uuid>` | Restore a trashed reference. |
| `purge <uuid>` | Send a trashed reference's `.bib` file and available attachments to macOS Trash as a recovery folder, then remove the library record. |

## Initial Scope

The first version supports:

1. Creating, editing, searching, trashing, and restoring references, with a recovery folder sent to macOS Trash on final removal.
2. Importing and exporting `.bib` files.
3. Adding, reassigning, removing, and opening file attachments, with PDFs opened in Preview.
4. Organizing references into collections and finding uncategorized references in Unfiled Items.
5. Copying citation keys to the clipboard.
6. Managing references, attachments, collections, and Trash from the CLI, with BibLaTeX import and export.

## Non-Goals

The initial version does not support:

- Cloud synchronization or collaboration.
- Browser extensions or online metadata retrieval.
- PDF annotations.
- Word processor integration.
- Automatic citation formatting.
- Bidirectional synchronization with `.bib` files.

## Design Principles

- Prefer native macOS components and straightforward implementations.
- Keep the application local-first and usable offline.
- Keep Swift and Rust responsibilities clearly separated.
- Preserve bibliographic data during import and export.
- Avoid unnecessary dependencies and abstractions.
- Add features incrementally without complicating the core architecture.
