# QuietClerk

**Private, on-device search and dictation for the Mac.**

QuietClerk is a sandboxed macOS app for private, on-device file search, with on-device dictation
planned. It replaces My Search Buddy, whose Rust search core it builds on.
See [PLAN.md](PLAN.md) for scope and roadmap.

## What Makes It Special

🚀 **Blazing Fast** - Powered by Tantivy (Lucene-grade search engine)
🔒 **Privacy-First** - 100% local, zero tracking, no data collection
🎯 **Smart Indexing** - Processes recent files first, skips unchanged content
🎨 **Delightful UX** - Animated search dog, sortable columns, instant preview
📦 **Content Search** - Index file contents with intelligent sampling
☁️ **Cloud-Aware** - Detects iCloud/OneDrive placeholders automatically

---

## Commercial Use

This project is licensed under the MIT License, which permits commercial use.

While the **source code** is open and free to inspect, modify, and use, the
**QuietClerk application** is a commercial product developed by Codeaccelerate LLC,
which will publish it on the Mac App Store (listing in preparation).

Revenue from the commercial app supports ongoing development and helps keep
the project active and well-maintained.

## Repository Structure

This is a **monorepo** containing macOS and iOS apps sharing a common Rust search core:

- **`core/finder-core`** - Rust search engine (indexing, querying, file scanning) - shared across platforms
- **`macos/`** - SwiftUI macOS application with modern Mac design
- **`ios/`** - iOS app (coming soon) - cross-cloud file search for iPhone/iPad
- **`scripts/`** - Build automation and universal binary creation
- **`macos/ci_scripts/`** - Xcode Cloud scripts (they must sit next to the Xcode project)

## Quick Start

### Prerequisites
- macOS 26 or later
- Xcode 26 or later
- [rustup](https://rustup.rs); `rust-toolchain.toml` selects the Rust version and targets

### Build Instructions

```bash
# 1. Clone the repository
git clone https://github.com/DrDavidL/quietclerk.git
cd quietclerk

# 2. Build universal Rust library (Intel + Apple Silicon)
bash scripts/build_finder_core_universal.sh

# 3. Build the Mac app (unsigned; open the project in Xcode to sign and run)
xcodebuild -project macos/QuietClerk.xcodeproj -scheme QuietClerk -configuration Debug \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
```

### Running Tests
```bash
# Rust tests
cargo test -p finder-core

# Swift FFI tests (macOS); needs the debug dylib from cargo
cargo build -p finder-core
(cd macos/Packages/FinderCoreFFI && swift test)
```

## Pricing & Availability

- **Planned:** a monthly or yearly App Store subscription with a free trial. Prices will be
  announced with the App Store listing.
- **Source stays MIT.** This repository remains MIT licensed, so you can inspect or fork the code, while the commercial App Store build is delivered under the subscription above. Contributions continue to be accepted under MIT-compatible terms.

## Indexing Model

- **Recent-aware results.** The index stores modified timestamps and the UI ships with a `Modified` sort toggle plus a last-indexed status, making it easy to surface the newest files right after a scan. On launch (and whenever you add/enable folders) the app runs an incremental pass that asks the index which files changed, so fresh files appear without a manual rebuild.
- **No double work.** Each document is fingerprinted via device/inode + path, so unchanged files are skipped without reopening their contents on subsequent runs.
- **Full builds stay fast.** Tantivy commits happen in batches (count or time based), letting the index refresh quickly while still delivering Lucene-grade search speed.
- **Content sampling (beta).** Plaintext is sniffed with binary heuristics and, when enabled, sampled according to your preference (target default: 10% total with 8% from the beginning and 2% from the tail; small files index fully).
- **PDF and Office text.** Text in PDFs (PDFKit), Word documents (.docx), PowerPoint decks (.pptx: slides, SmartArt and speaker notes) and Excel workbooks (.xlsx: text cells and sheet names, not numbers) is extracted by a bundled helper process that has no file or network access; the app reads the file and hands it the bytes. The older .doc, .ppt and .xls formats are searchable by name only. A document that crashes or hangs the helper is indexed by name only until the file changes. Scanned PDFs without a text layer are searchable by name only (no OCR yet).
- **Cloud-aware metadata.** Files that still live exclusively in iCloud/OneDrive/Dropbox placeholders are indexed by name and path, labelled with a cloud badge in results, and offer a download when you open or preview them. QuietClerk never downloads them for indexing; once the file becomes available locally, the next incremental pass upgrades it with full content.

### Content Coverage Preference (beta)

We are rolling out a user-facing knob for how much text to index per file:

- **Default target:** 10% coverage (8% head, 2% tail) so search stays representative without ballooning the index. This keeps snippets meaningful even for large reports.
- **Small files:** Anything under 128 KB is ingested in full regardless of the slider to preserve exact matches.
- **Upcoming controls:** The macOS preferences panel gains an `Indexing ▸ Content coverage` slider (2%–50%) and we will expose the same value as `QUIETCLERK_CONTENT_PERCENT` for CLI/automation use.
- **Why it matters:** Lower percentages keep the index lean on huge datasets; higher percentages are ideal for research archives where the tail carries citations or appendices you routinely search.

## Privacy at a glance

> **Local-only.** Indexing and search happen entirely on your device.  
> **No uploads.** The app never sends file names or contents anywhere.  
> **Transparent permissions.** You choose folders; access is sandboxed via security-scoped bookmarks.  
> **No telemetry.** We don’t collect analytics.  
> **App Store privacy label:** *Data Not Collected* (see [`Resources/PrivacyInfo.xcprivacy`](macos/Resources/PrivacyInfo.xcprivacy)).

## Trust & documentation

- [PRIVACY.md](PRIVACY.md) – how permissions, storage, and networking work (spoiler: they don’t phone home).
- [SECURITY.md](SECURITY.md) – responsible disclosure guidelines and expectations for contributors.
- CI guardrails: secret scanning (GitHub + Gitleaks + TruffleHog) and license checks run on every pull request.
- License: [MIT](LICENSE). Third-party licenses must be on the `deny.toml` allow list (MIT, Apache-2.0, BSD, ISC, Unicode-3.0, Unlicense, CC0, Zlib, and file-level copyleft MPL-2.0); GPL, LGPL and AGPL are excluded for App Store compatibility.

### Key open-source dependencies (permissive licenses)

- [tantivy](https://crates.io/crates/tantivy) – MIT
- [globset](https://crates.io/crates/globset) – MIT OR Unlicense
- [rayon](https://crates.io/crates/rayon) – MIT OR Apache-2.0
- [aho-corasick](https://crates.io/crates/aho-corasick) – MIT OR Unlicense
- [walkdir](https://crates.io/crates/walkdir) – MIT OR Unlicense
- [ignore](https://crates.io/crates/ignore) – MIT OR Unlicense
- [serde](https://crates.io/crates/serde) – MIT OR Apache-2.0
- [anyhow](https://crates.io/crates/anyhow) – MIT OR Apache-2.0

## Features

### Search & Discovery
- ⌨️ **Search panel** - A global shortcut (⇧⌘Space by default, or ⌃⇧Space if another app holds it; configurable) opens a floating search panel over any app: type, use the arrow keys, Return to open, ⌘Return to reveal, ⌘Y for Quick Look, Esc to close
- 📄 **PDF and Office text** - Finds words inside PDFs, Word, PowerPoint and Excel files, not just their names
- 🔍 **Multi-scope Search** - Search by name, content, or both
- 📊 **Sortable Results** - Click column headers (Name, Size, Modified, Relevance)
- 🏷️ **File Type Badges** - Color-coded extension tags (PDF, DOC, XLS, etc.)
- ⚡ **Quick Filters** - One-click filters for Office docs, PDFs, spreadsheets
- 🖱️ **Right-click menu** - Open With, copy, share, download or free up cloud files, move to Trash
- 👁️ **Quick Look** - Press Spacebar for instant preview
- 📂 **Smart Opening** - Enter to open, Double-click, or ⌘R to reveal in Finder

### Indexing Intelligence
- 🏷️ **Names First** - Files in a new folder become searchable by name as it is listed; text follows
- 👀 **Watches Your Folders** - Files you save, rename or delete are re-indexed within seconds
- 🕐 **Recent-First** - Newest files' text indexed first (last 90 days → 6 months → year → older)
- 🔄 **Incremental Updates** - Only processes new/changed files
- ☁️ **Cloud Detection** - Identifies iCloud/OneDrive placeholders automatically
- 🚫 **Hidden File Protection** - Skips system files and secrets automatically
- 🎯 **Smart Sampling** - Configurable content coverage (2%-50%)

### User Experience
- 🐕 **Animated Mascot** - Cute digging dog during search, holds bone when done!
- 📍 **Location Management** - Multi-folder support with enable/disable toggles
- ⌨️ **Keyboard Shortcuts** - Spacebar (preview), Enter (open), ⌘R (reveal)
- 🎨 **File Icons** - Context-aware icons for documents, images, code, archives
- 🌙 **Native macOS** - SwiftUI design, follows system appearance

### Security & Privacy
- 🔐 **Sandboxed** - Full App Store sandbox compliance
- 🏠 **Local-Only** - Zero network access, no data transmission
- 🔒 **Security-Scoped Bookmarks** - User-controlled folder access only
- 🚫 **No Tracking** - Zero analytics, telemetry, or data collection
- 📜 **Privacy Manifest** - Complete transparency (PrivacyInfo.xcprivacy)

## Project Status

**Status:** In development as QuietClerk (see [PLAN.md](PLAN.md)). The search features below come
from My Search Buddy; dictation is planned.
**Platform:** macOS 26+
**Architecture:** Universal Binary (Intel + Apple Silicon)

### Recent Milestones
- ✅ Security audit complete (all vulnerabilities fixed)
- ✅ Memory leaks resolved
- ✅ Thread safety ensured
- ✅ Performance optimizations applied
- ✅ Sortable columns with visual indicators
- ✅ Animated search mascot
- ✅ TestFlight-ready build

### Roadmap
- 📝 DOC, RTF, ODT and DOCX headers/footnotes
- 🔤 OCR for scanned PDFs
- 🌐 HTML/Markdown support
- 📊 Advanced search syntax (filters, operators)
- 🎨 Custom color themes
- ⚙️ Advanced indexing preferences

---

## Documentation

- **[TESTFLIGHT_DISTRIBUTION.md](TESTFLIGHT_DISTRIBUTION.md)** - Complete TestFlight setup guide
- **[docs/archive/](docs/archive/)** - My Search Buddy history, including its 2025 security audit
- **[PRIVACY.md](PRIVACY.md)** - How permissions and storage work
- **[SECURITY.md](SECURITY.md)** - Responsible disclosure guidelines

---

## Contributing

We welcome contributions! This project uses:
- **Rust** (finder-core) - Search engine, indexing, FFI
- **Swift/SwiftUI** (`macos/`) - macOS user interface
- **MIT License** - Permissive, commercial-friendly

### Accepted Licenses
✅ MIT, Apache-2.0, BSD, ISC, Unicode-3.0, MPL-2.0, Unlicense, CC0, Zlib
❌ GPL, LGPL, AGPL (App Store compatibility)

### Guidelines
1. Fork the repository
2. Create a feature branch (`git checkout -b feature/amazing-feature`)
3. Commit your changes with clear messages
4. Push to your branch (`git push origin feature/amazing-feature`)
5. Open a Pull Request

All contributions are accepted under MIT-compatible terms.

---

## Support & Community

- 🐛 **Bug Reports:** [GitHub Issues](https://github.com/DrDavidL/quietclerk/issues)
- 💡 **Feature Requests:** [GitHub Discussions](https://github.com/DrDavidL/quietclerk/discussions)
- 📧 **Contact:** david at codeaccelerate.com
- 🔒 **Security Issues:** See [SECURITY.md](SECURITY.md) for responsible disclosure

---

## Acknowledgments

### Core Technologies
- **[Tantivy](https://github.com/quickwit-oss/tantivy)** - Blazing fast search engine (MIT)
- **SwiftUI** - Modern macOS UI framework
- **Rust** - Memory-safe systems programming

### Key Dependencies
All dependencies use permissive open-source licenses:
- [tantivy](https://crates.io/crates/tantivy) - MIT
- [globset](https://crates.io/crates/globset) - MIT OR Unlicense
- [anyhow](https://crates.io/crates/anyhow) - MIT OR Apache-2.0
- [serde](https://crates.io/crates/serde) - MIT OR Apache-2.0


---

## License

**MIT License** - See [LICENSE](LICENSE) file for details.

Copyright (c) 2025 Codeaccelerate LLC

Permission is hereby granted, free of charge, to use, modify, and distribute this software for any purpose, commercial or non-commercial, subject to the MIT license terms.

---

**Made with ❤️ for Mac users who deserve better search**

## FFI Header

- `core/finder-core/include/finder_core.h` is committed for the Swift bridge. Regenerate it with:
  ```bash
  cbindgen --config core/finder-core/cbindgen.toml --crate finder-core --output core/finder-core/include/finder_core.h
  ```
- Build the dynamic library for Swift with `cargo build -p finder-core` (debug) or `cargo build -p finder-core --release` and point `FINDER_CORE_DYLIB` at the resulting `.dylib` before running Swift tests.
