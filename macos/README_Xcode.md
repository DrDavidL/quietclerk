# Building QuietClerk (SwiftUI app)

## Prerequisites

- macOS 26 and Xcode 26 or newer
- [rustup](https://rustup.rs). The repo's `rust-toolchain.toml` pins the Rust version and the
  `aarch64-apple-darwin` and `x86_64-apple-darwin` targets; rustup installs them on first use.

## Steps

1. Open the project:

   ```bash
   open macos/QuietClerk.xcodeproj
   ```

2. Select the **QuietClerk** scheme and build or run. The target's "Build finder-core" phase runs
   `scripts/build_finder_core_universal.sh` on every build, producing the universal
   `target/release/libfinder_core.dylib` that the app links and embeds.

Signing uses team `L7957BSAPL` (Codeaccelerate LLC) with automatic signing. A command-line build
without signing:

```bash
xcodebuild -project macos/QuietClerk.xcodeproj -scheme QuietClerk -configuration Debug \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO
```

To test purchases locally, choose Product > Scheme > Edit Scheme > Run > Options and set
**StoreKit Configuration** to `QuietClerk.storekit`. The shared scheme leaves it unset so a fresh
checkout runs against the App Store sandbox.

## Troubleshooting

- **"library 'finder_core' not found"**: the build phase failed; check its log for cargo or rustup
  errors.
- **Linker errors or missing modules**: clean the build folder (Shift-Cmd-K) and build again.
