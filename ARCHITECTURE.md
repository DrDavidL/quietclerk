# Architecture - QuietClerk

## Monorepo Structure

This repository uses a **monorepo architecture** to share the Rust search core between macOS and iOS applications.

```
quietclerk/
├── core/                          # Shared Rust core
│   └── finder-core/               # Search engine library
│       ├── src/                   # Rust source code
│       ├── include/               # C FFI headers
│       ├── Cargo.toml
│       └── cbindgen.toml
│
├── macos/                         # macOS application
│   ├── QuietClerk.xcodeproj
│   ├── QuietClerk/                # SwiftUI app code
│   ├── QuietClerkExtractor/       # XPC helper that parses document bytes (sandbox only)
│   ├── ci_scripts/                # Xcode Cloud (must sit next to the .xcodeproj)
│   │   ├── ci_post_clone.sh       # Install the pinned Rust toolchain
│   │   └── ci_pre_xcodebuild.sh   # Build Rust before Xcode
│   ├── Packages/
│   │   └── FinderCoreFFI/         # Swift wrapper for Rust core
│   │       └── Sources/
│   │           ├── FinderCoreFFI/ # Swift interface, retry ledger, quarantine
│   │           ├── FinderCoreShims/ # C bridging layer
│   │           └── DocumentText/  # PDF and Office parsing, safe file reading
│   ├── Resources/
│   └── README_Xcode.md
│
├── ios/                           # iOS application (coming soon)
│   ├── README.md                  # iOS roadmap and plans
│   └── (Future iOS app structure)
│
├── scripts/                       # Build automation
│   └── build_finder_core_universal.sh  # Builds universal binary for macOS
│
├── docs/                          # Documentation
├── Cargo.toml                     # Rust workspace configuration
├── rust-toolchain.toml            # Pinned Rust version and targets
├── README.md                      # Main documentation
└── PLAN.md                        # Scope, phases, decisions
```

## Component Responsibilities

### 1. Core (`core/finder-core/`)

**Language:** Rust
**Purpose:** Shared search engine used by both macOS and iOS

**Responsibilities:**
- File system scanning and indexing
- Full-text search using Tantivy
- Metadata extraction
- Content sampling and analysis
- Query processing and ranking

**Build outputs:**
- `libfinder_core.dylib` - Dynamic library for macOS (universal binary)
- `libfinder_core.a` - Static library for iOS (future)
- `finder_core.h` - C FFI header for Swift bridge

### 2. macOS App (`macos/`)

**Language:** Swift/SwiftUI
**Platform:** macOS 26+

**Responsibilities:**
- User interface and UX
- File system permissions management
- Security-scoped bookmarks
- Quick Look integration
- App Store subscription management
- Settings and preferences

**Key components:**
- `QuietClerk/` - Main app code: main window, the global-hotkey search panel (`SearchPanel.swift`,
  `HotKeyCenter.swift`), indexing (`IndexCoordinator.swift`), extraction client
- `QuietClerkExtractor/` - XPC service embedded at `Contents/XPCServices/`; its only entitlement is
  the App Sandbox
- `Packages/FinderCoreFFI/` - Swift wrapper around Rust core
  - `FinderCoreShims` - C header bridging layer
  - `FinderCoreFFI` - Swift-friendly API, plus the retry ledger and quarantine
  - `DocumentText` - PDF (PDFKit) and Word, PowerPoint and Excel (own bounded ZIP reader +
    XMLParser) text, and a file reader that never downloads cloud-only files

### Document text extraction

1. `IndexCoordinator` reads a PDF or DOCX with `FileReader` (regular files only, 64 MiB cap
   enforced while reading, cloud-only files skipped). From a PowerPoint or Excel file, which can be
   far larger and mostly pictures, `OfficePackage` copies only the still-compressed text parts into
   a small ZIP; the app decompresses and parses nothing.
2. `ExtractionClient` sends the bytes to `QuietClerkExtractor` over XPC, one document at a time.
3. The helper parses them with `DocumentText` and replies with the text. A watchdog ends the helper
   if one parse takes over 30 seconds; the app quarantines that document (name-only) until it changes.

When a file type gains text extraction, existing entries must be read again. Raising
`contentExtractionVersion` rebuilds the whole index; `DocumentText.indexToken` instead changes the
version token of the new types only, so just those files are read again in the next pass.
4. The text goes to Rust through `fc_add_or_update`. Files whose text could not be read yet are
   indexed by name and kept in a retry ledger; once readable they are rewritten with
   `fc_add_or_update_forced`.

### Indexing order

Each run has a quick phase and a background phase over every saved folder; new folders go first.
While a folder is listed, every file the index lacks gets a name-only entry marked "text pending"
(`fc_add_name_if_absent`; its stored change token is `u64::MAX`, which never matches a real file
version). Names are written in batches of 200 and become searchable as the listing goes (a batch is
committed once 2 seconds have passed since the last commit). The quick
phase then reads text for up to 500 of the newest files from the last 90 days among the entries it
listed. It lists the whole folder for a new folder or an empty index, and at most 20,000 entries
otherwise (so in a large folder already indexed, the newest files may not be among them). The background phase lists everything and reads text newest
first, replacing each pending entry. Writes are committed about every 2 seconds. A cancelled run,
or a failed commit, discards everything staged since the last commit (`fc_rollback`), so the next
run redoes it.

### Watching for changes

`FolderWatcher` (owned by `AppDelegate`, so it runs with no window open) watches every saved
folder with one FSEvents stream and records changed paths in a `ChangeLedger` (byte-keyed, in
`FinderCoreFFI`). About 3 seconds after changes settle (at most 15), the coordinator runs a
targeted pass: names first (committed), then text for the changed files, then removals for
deleted or renamed ones. A changed folder is listed again; lost events, or more than 5,000
entries, start a normal run instead. An entry leaves the ledger only after a pass that covered it
committed, or after a complete full run that started after it was recorded, so a cancelled,
failed or superseded pass loses nothing. While another run is going, changes wait for it to end.

Search passes the enabled folders and any ticked file types to `fc_search`, which filters inside
the Tantivy query so the result limit counts only eligible files. File types travel separately from
the words, so ticking one leaves partial-word matching on.

### 3. iOS App (`ios/`) - Coming Soon

**Language:** Swift/SwiftUI
**Platform:** iOS 16.0+

**Planned responsibilities:**
- Cross-cloud file search (iCloud, Dropbox, Google Drive, OneDrive)
- Files app integration
- Cloud provider API integration
- Siri shortcuts and widgets
- Share extension

## Build Process

### macOS Build Flow

```mermaid
graph TD
    A[Xcode Build] --> B[Run build script]
    B --> C[Build Rust core x86_64]
    B --> D[Build Rust core arm64]
    C --> E[Create universal binary]
    D --> E
    E --> F[Set install name to @rpath]
    F --> G[Generate dSYM]
    G --> H[Sign library]
    H --> I[Copy to app bundle]
    I --> J[Build Swift code]
    J --> K[Link with Rust dylib]
    K --> L[Package app]
```

**Steps:**
1. Xcode runs `scripts/build_finder_core_universal.sh` on every build (cargo itself is incremental)
2. Script builds Rust for both architectures
3. Creates universal binary with `lipo`
4. Sets library install name to `@rpath/libfinder_core.dylib`
5. Generates dSYM for crash reporting
6. Signs the library (if code signing enabled)
7. Copies to `target/release/`
8. Xcode links Swift code against that universal dylib (Debug and Release)
9. Embeds and re-signs the library in `QuietClerk.app/Contents/Frameworks/`

### iOS Build Flow (Future)

```
1. Build Rust for iOS architectures (arm64, arm64-simulator)
2. Create XCFramework or static library
3. Xcode links Swift code
4. Package app with embedded framework
```

## FFI Bridge Architecture

### Layer 1: Rust Core (C ABI)

```rust
// finder-core/src/lib.rs
#[no_mangle]
pub extern "C" fn finder_search(query: *const c_char) -> *mut SearchResults {
    // Implementation
}
```

### Layer 2: C Header (maintained by hand)

```c
// core/finder-core/include/finder_core.h
void* finder_search(const char* query);
```

`finder_core.h` is edited by hand alongside `ffi.rs`; cbindgen is not part of the build (the
`cbindgen.toml` in the crate is unused). When a struct changes, update `ffi.rs`, the header, both
Swift wrappers (`FinderCore.swift`, `FinderCoreFFI.swift`) and `FC_ABI_VERSION` together; the Swift
side refuses a library whose `fc_abi_version()` differs.

### Layer 3: C Shims (Bridge to Swift)

```c
// macos/Packages/FinderCoreFFI/Sources/FinderCoreShims/include/finder_core_shim.h
#include "../../../../../../core/finder-core/include/finder_core.h"
```

### Layer 4: Swift Wrapper

```swift
// macos/Packages/FinderCoreFFI/Sources/FinderCoreFFI/FinderCore.swift
import FinderCoreShims

public class FinderCore {
    public func search(query: String) -> [SearchResult] {
        // Call C FFI, convert results to Swift types
    }
}
```

## Shared Code Strategy

### Currently Shared
- ✅ Rust search core (`core/finder-core/`)
- ✅ C FFI interface
- ✅ Build scripts (with platform detection)

### Platform-Specific
- macOS: Full file system access, Finder integration
- iOS: Cloud provider APIs, Files app integration

### Future Shared Components
- Search algorithm logic
- Indexing strategies
- Content extraction utilities
- Common SwiftUI views (search results, file badges)

## Development Workflow

### Working on macOS App

```bash
# Build Rust core
bash scripts/build_finder_core_universal.sh

# Open Xcode project
open macos/QuietClerk.xcodeproj

# Or build from command line (unsigned)
xcodebuild -project macos/QuietClerk.xcodeproj -scheme QuietClerk -configuration Release \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
```

### Working on Rust Core

```bash
# Run tests
cargo test -p finder-core

# Build for development
cargo build -p finder-core

# Build for release
cargo build -p finder-core --release
```

### Preparing for iOS Development

```bash
# Install iOS targets
rustup target add aarch64-apple-ios
rustup target add aarch64-apple-ios-sim

# Create iOS build script (future)
# scripts/build_finder_core_ios.sh
```

## Why Monorepo?

### Advantages
1. **Single source of truth** - One repo, one version, one set of issues
2. **Atomic changes** - Update Rust core and both apps in one commit
3. **Shared CI/CD** - One build pipeline for all platforms
4. **Easier testing** - Changes can be tested across platforms immediately
5. **Simplified dependencies** - One `Cargo.lock`, one `Cargo.toml`

### Trade-offs
- Larger repo size
- Need clear directory separation
- Platform-specific builds must not interfere

## Platform-Specific Considerations

### macOS
- **Universal binary required** (Intel + Apple Silicon)
- **Sandboxing:** App sandbox enabled, user script sandboxing disabled (for build scripts)
- **Code signing:** Required for App Store distribution
- **Entitlements:** File access, user-selected files
- **dSYM required:** For crash reporting to App Store

### iOS (Future)
- **Static library preferred** (easier App Store submission)
- **Bitcode:** May be required depending on App Store policy
- **Background processing:** Limited for indexing
- **Cloud provider SDKs:** Required for cross-cloud search
- **Files app provider:** Integration for seamless access

## Testing Strategy

### Rust Core Tests
```bash
cargo test -p finder-core
```

### Swift FFI Tests (macOS)
```bash
cd macos/Packages/FinderCoreFFI
swift test
```

### Integration Tests
- Manual testing of search functionality
- Quick Look preview testing
- File system permission testing
- Cloud file detection testing

## Deployment

### macOS App Store
1. Archive app in Xcode
2. Upload to App Store Connect
3. Submit for review
4. Version: Managed in Xcode build settings

### iOS App Store (Future)
1. Archive iOS app
2. Upload to App Store Connect
3. Submit for review

## Version Management

- **Rust core:** Version in `core/finder-core/Cargo.toml`
- **macOS app:** Marketing version and build number in Xcode project settings
- **iOS app (future):** Separate versioning from macOS

## Resources

- [Swift/Rust FFI Guide](https://mozilla.github.io/uniffi-rs/)
- [Tantivy Search Engine](https://github.com/quickwit-oss/tantivy)
