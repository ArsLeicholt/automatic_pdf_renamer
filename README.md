# Automatic PDF Renamer

A macOS menu bar application that automatically renames PDF files based on their metadata.

## Overview

Automatic PDF Renamer is a lightweight macOS menu bar utility designed for researchers, academics, and anyone who works with large collections of PDF documents. It watches one or more folders and renames PDFs into consistent, meaningful filenames based on embedded metadata, text content, and (optionally) Crossref / arXiv lookups.

## Features

- **Persistent folder list** — your monitored folders survive restarts via security-scoped bookmarks
- **Recursive monitoring** — subfolders are watched too
- **DOI & arXiv online enrichment** — when local metadata is thin, looks up the DOI or arXiv ID via Crossref / arXiv and fills in title / author / journal / year
- **Download-safe** — waits for the file size to stabilise and skips `.crdownload` / `.part` / `.download` siblings before touching anything
- **Concurrent initial scan** — processes up to 3 PDFs in parallel via an OperationQueue (no more `sleep(0.5)` between files)
- **Per-folder naming pattern** — pick a different pattern for each watched folder from its submenu
- **Smart conflict resolution** — appends `_2`, `_3`, … instead of failing on name collisions
- **Already-processed cache** — file identifiers are tracked so relaunches are instant for huge folders
- **Robust author parsing** — handles `"Last, First"`, multi-word last names like *van der Berg*, *de la Cruz*, *Mc Carthy*
- **Modern launch-at-login** — uses `SMAppService` (macOS 13+) instead of fragile AppleScript
- 5 academic naming patterns to choose from
- Sandboxed, ad-hoc signed, universal binary (Apple Silicon + Intel)
- 100% local processing for the core rename; network is only used for optional DOI/arXiv lookup

## Installation

### Option 1: Download Release

1. Download the zip from the latest release on [Releases](../../releases)
2. Unzip and drag `Automatic PDF Renamer.app` to your Applications folder
3. Launch from Applications or Spotlight

**First launch:** the app is ad-hoc signed, not notarized by Apple, so macOS blocks it the first time. After the warning, open **System Settings → Privacy & Security**, find the message about *Automatic PDF Renamer* and click **Open Anyway** (on macOS 13–14, Control-click the app → **Open** also works). This is needed only once. If macOS instead reports that the app "is damaged", remove the download quarantine flag and open it again:

```bash
xattr -dr com.apple.quarantine "/Applications/Automatic PDF Renamer.app"
```

### Option 2: Build from Source

Requires macOS 13.0+ and the command line developer tools.

```bash
git clone https://github.com/ArsLeicholt/automatic_pdf_renamer.git
cd automatic_pdf_renamer
./build.sh
```

`build.sh` compiles a universal binary (arm64 + x86_64), assembles the `.app` bundle, and ad-hoc code-signs it with the entitlements required for the sandbox + security-scoped bookmarks.

## Usage

1. Launch the app — look for the document icon in your menu bar
2. Click → **Add Folder to Monitor…**
3. Hover any folder in the menu to pick its naming pattern, reveal it in Finder, or remove it
4. Drop PDFs into the folder; they get renamed in the background

Example transformation (illustrative; the result depends on what the PDF's metadata and text contain):

```
Before: journal.pone.0123456.pdf
After:  Smith_Machine_Learning_Applications_PLOS_2024.pdf
```

Fields that cannot be found are filled with placeholders: `Unknown_Author`, `Unknown_Title`, `Unknown_Year`, `Unknown_Journal`.

## How online enrichment works

When the embedded PDF metadata is missing fields, the app extracts text from the first two pages and looks for:

- A DOI (`10.xxxx/yyyy`) → resolved via the [Crossref REST API](https://api.crossref.org)
- An arXiv identifier written as `arXiv:2401.12345` or as an `arxiv.org/abs/…` / `arxiv.org/pdf/…` link (new-style IDs `YYMM.NNNN` or `YYMM.NNNNN`, optional version suffix) → resolved via the [arXiv API](https://export.arxiv.org/api/query). A bare number such as `2401.12345` without the `arXiv:` prefix is not detected.

Results are merged into the local metadata before the filename is built. Each request has a short timeout; if the network is down or the lookup fails, the app falls back to text-only extraction.

## Naming patterns

| Pattern | Example |
|---|---|
| `authorTitleJournalYear` | `Smith_Machine_Learning_in_Biology_Nature_2023.pdf` |
| `titleAuthorYear`        | `Machine_Learning_in_Biology_Smith_2023.pdf` |
| `authorYearTitle`        | `Smith_2023_Machine_Learning_in_Biology.pdf` |
| `yearAuthorTitle`        | `2023_Smith_Machine_Learning_in_Biology.pdf` |
| `authorTitleYear`        | `Smith_Machine_Learning_in_Biology_2023.pdf` |

## Project structure

```
├── Sources/
│   ├── main_fixed.swift              # Menu bar UI, SMAppService launch-at-login
│   ├── FileMonitor.swift             # FSEvents watcher + OperationQueue
│   ├── PDFMetadataExtractor.swift    # PDFKit metadata + text fallback + online enrichment
│   ├── OnlineMetadataResolver.swift  # Crossref / arXiv lookups
│   ├── AuthorParser.swift            # Last-name extraction with particle handling
│   ├── ProcessedFileTracker.swift    # Persistent cache of processed file IDs
│   ├── NamingPatternManager.swift    # Filename pattern enum
│   └── SimpleFolderManager.swift     # Folder list + security-scoped bookmarks
├── Scripts/
│   └── Info.plist
├── Automatic PDF Renamer.entitlements
├── AppIcon.icns
└── build.sh                          # Universal-binary build + codesign
```

## License

MIT — see [LICENSE](LICENSE).
