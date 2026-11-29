# AGENTS.md

Shared instructions for every coding agent in QuietClerk. `CLAUDE.md` imports this file; keep rules
here only.

QuietClerk is a sandboxed Mac App Store menu-bar app: on-device file search (Rust `finder-core`,
Tantivy) and dictation, published by Codeaccelerate LLC. The repo is public; readable source backs the
privacy claim. [PLAN.md](PLAN.md) is the source of truth for scope, phases and decisions.

## Commands

```bash
cargo test -p finder-core                        # Rust core, fastest check
cargo build -p finder-core                       # required before swift test (links target/debug)
(cd macos/Packages/FinderCoreFFI && swift test)  # Swift FFI wrapper
xcodebuild -project macos/QuietClerk.xcodeproj -scheme QuietClerk -configuration Debug \
  -destination 'platform=macOS' build CODE_SIGNING_ALLOWED=NO   # app build, as CI runs it
```

`rust-toolchain.toml` pins Rust for local builds, GitHub CI and Xcode Cloud; rustup installs it on
first use. The Xcode target's "Build finder-core" phase runs `scripts/build_finder_core_universal.sh`
on every build and links and embeds the universal `target/release/libfinder_core.dylib`; `swift test`
links `target/debug` instead.

## Hard rules

- **Minimum macOS 26.** Both tools rely on Apple's system models (SpeechAnalyzer, Foundation
  Models, NaturalLanguage). Do not lower the deployment target or add fallbacks for older systems.
- **App Sandbox stays on.** Add an entitlement only with a matching PRIVACY.md update in the same
  change; App Review and the privacy claim both depend on the entitlement list being minimal. This
  covers the extraction helper too: `macos/QuietClerkExtractor/QuietClerkExtractor.entitlements`
  holds only `app-sandbox` (no file or network access), and document bytes reach it over XPC.
- **Privacy label "Data Not Collected."** No network calls except the optional model download
  PLAN.md describes, and no analytics, telemetry, crash-reporting or ad SDKs. File names, contents,
  audio and transcripts never leave the Mac. Keep `macos/Resources/PrivacyInfo.xcprivacy` accurate.
- **No model weights in the app bundle.** Models come from the system or a separate optional
  download into the sandbox container. Never commit weights to the repo either.
- **No PHI, ever.** Test data and fixtures are synthetic. Dictation test audio is recorded from
  synthetic scripts, never from patient encounters or real clinical notes.
- **Dependencies:** no version released within the last 7 days (crates, Swift packages, GitHub
  Actions); check publish dates before committing a lockfile. Pin Actions to full commit SHAs and
  run cargo with `--locked` in CI. Any non-local Swift package or remote binary target fails
  `scripts/check_no_remote_swift_packages.py`; review its license before changing that guard.

## Signing and release

- Bundle ID `app.quietclerk.mac`, team `L7957BSAPL` (Codeaccelerate LLC). Never the personal team.
- Xcode Cloud finds `ci_scripts/` only next to the project: keep it at `macos/ci_scripts/`.
- Agents never change App Store Connect, the developer portal, or Xcode Cloud workflows; list what
  David must do instead.

## Git

Commit on a branch. Pushing, opening a PR and merging need David's explicit approval.

## Reviewed development

Use the `reviewed-development` skill for substantive changes and for safety-sensitive policy,
installation, authentication, dependency, CI, service, or release documentation. This explicitly
authorizes the skill's bounded delegation and external read-only review chain. Repository-local
commands, invariants, secret-handling rules, tests, and release or publication authority remain
controlling.

## Doc map

| Before touching | Read |
| --- | --- |
| Scope, phases, model strategy | `PLAN.md` |
| Entitlements, network, data handling | `PRIVACY.md`, `macos/Resources/PrivacyInfo.xcprivacy` |
| Rust core, FFI, build pipeline | `ARCHITECTURE.md` |
| Archiving and TestFlight | `TESTFLIGHT_DISTRIBUTION.md` |
