# TinyRefs

<img src="Resources/TinyRefsIcon.svg" alt="TinyRefs app icon" width="112">

TinyRefs is a lightweight macOS app for organizing references, bibliographies,
and PDF attachments. It includes a command-line tool and is a work in progress.

## Installation

```sh
make install
```

This builds and installs the release app at `~/Applications/TinyRefs.app` and
the CLI at `~/.local/bin/tinyrefs`. Running it again replaces both installed copies.

## macOS app

- Create, edit, and search references in a native macOS interface.
- Organize references into nested collections with drag and drop.
- Import `.bib` files and export selected references, collections, or full libraries.
- Order attachments, preview them with Quick Look, and open them in their default apps.
- Open and manage multiple local libraries.
- Create a standalone copy of the current library with **File → Back Up Library…**.
  Open the backup folder with **File → Open Library…**.

### Share references and attachments

Choose **Apple Archive** in **Export…** to save the selected scope as an `.aar`
file. When extracted, it contains one folder per reference with a `.bib` file,
the attachments, and a root `manifest.json` that describes how to import them.
Use **File → Import…** and select the archive or its extracted folder. You can
also drag an archive onto the reference list or a collection.

### Import conflicts

When a bibliography import contains duplicate citation keys, the app opens a
sheet with reference previews. You can rename or skip incoming entries, or
overwrite the stored metadata with an incoming entry. Archive overwrites merge
attachments by default. Uncheck **Merge Attachments** to replace the existing
attachments with the incoming set. Renaming updates the entry’s key while
BibLaTeX fields such as `crossref` retain their source values.

## Command-line tool

Use `tinyrefs` to import a bibliography, search the library, or export
references. If running from a local build, use `.build/release/tinyrefs` in place
of `tinyrefs`.

```sh
tinyrefs import references.bib
tinyrefs query Haskell
tinyrefs export library.bib
tinyrefs --help
```

Use `-` to import from stdin or export to stdout. Query results can be passed
as UUIDs to another command or read as JSON. Replace `Reading List` with the
name of an existing collection.

```sh
tinyrefs import --preview - < references.bib
tinyrefs query --ids Haskell | tinyrefs export --ids-from - -
tinyrefs query --ids Haskell | tinyrefs collection add --ids-from - "Reading List"
tinyrefs query --json Haskell
```

Use `import --json` to load a JSON file produced by `export --json` or
`import --preview`. Combine `--json` and `--preview` to preview JSON input.

### Import conflicts

A CLI import with duplicate citation keys reports all conflicting keys to
stderr and exits with an error before saving any entries. When a key belongs
to a stored reference, the diagnostic includes its UUID.

### Export and import an archive

Use `export --archive` to include attachments and collections in an Apple Archive
file. The `import` command accepts the archive or its extracted folder.

```sh
tinyrefs export --archive --collection "Reading List" "Reading List.aar"
tinyrefs import --database "Other Library" "Reading List.aar"
```

### Reorder an attachment

Use the attachment UUID from `attach` or `show` to move it within its reference.
Negative offsets move it earlier, positive offsets move it later, and zero
leaves it in place. An offset past either end moves it to that end.

```sh
tinyrefs reorder "$ATTACHMENT_UUID" --offset -2
```

### Back up a library

`backup` copies the SQLite database and available attachments into a standalone
library. Choose an unused folder name under an existing directory outside the
source library. Use `--database` to select a source other than the default library.

```sh
tinyrefs backup "$HOME/Documents/TinyRefs Backup"
tinyrefs backup --database "Research Library" "Research Backup"
```

The command prints the backup path and warns on stderr about any missing
attachment files.

## Library storage

The SwiftUI app and CLI share a local library at
`~/Library/Application Support/TinyRefs` by default. SQLite stores references
and collections, while managed copies of attached files live in `attachments/`.
A Rust library reads and writes BibLaTeX (`.bib`) files and preserves custom
fields during import and export.

## Tips

### Fetch BibTeX by DOI

From the repository, replace `YOUR_DOI` with the DOI and pipe the output of
[`scripts/fetch-doi`](scripts/fetch-doi) directly into the CLI.

```sh
scripts/fetch-doi YOUR_DOI | tinyrefs import -
```

### Sync with a cloud folder

Use **File → New Library…** and choose a cloud-synced folder as the location.
For an existing library, use **File → Back Up Library…** to create a copy there,
then switch to that copy with **File → Open Library…**.

Keep the entire library folder available locally on each Mac, including its
database and `attachments/` directory. Use the library on one Mac at a time.
Finish any CLI commands using the library, quit TinyRefs, and wait for the
folder to finish syncing before opening the library on another Mac.

## Development

TinyRefs runs on macOS 26 or later. Building requires Swift 6.4 or later,
a macOS 26 or later SDK, and a Rust toolchain that supports the 2024 edition.

- `make bundle` builds and locally signs the release app. Launch it with
  `open .build/TinyRefs.app`.
- `make cli` builds the release CLI at `.build/release/tinyrefs`.
- `make build` creates a debug build.
- `make test` runs the Rust and Swift tests.
- `make clean` removes build outputs, including the app bundle. SwiftPM also
  clears custom files and caches placed in `.build`.
