# QuietClerk plan

QuietClerk replaces My Search Buddy. It is a Mac menu-bar app with two private, on-device AI tools:

- **Find**: a hotkey opens a search panel that finds files by keyword or by meaning, and shows which
  files each answer came from.
- **Dictate**: hold a hotkey, speak, and the text appears and is copied, with strong medical vocabulary.

Nothing leaves the Mac. There is no account and no telemetry; the App Store privacy label stays
"Data Not Collected." Buyers are privacy-minded professionals, especially clinicians, lawyers and
researchers.

## Principles

1. **Two tools, no clutter.** The menu bar holds Find, Dictate, and Settings. Settings holds
   folders, models, and subscription. Nothing else.
2. **No model weights in the app bundle.** The download stays small and updates stay light. Models
   come from the system (preferred) or from a separate, optional download.
3. **Local only.** No file names, contents, audio or text are sent anywhere.

## Model strategy

| Tool | Default (no download by the app) | Optional download | Decide by |
|---|---|---|---|
| Dictate | Apple SpeechAnalyzer / SpeechTranscriber (macOS 26, system-managed assets) | Whisper large-v3-turbo (~1.6 GB), labelled "Medical accuracy" | Word error rate on the medical-term test set (below) |
| Find, by meaning | Apple NaturalLanguage contextual embeddings | A small embedding model, only if Apple's falls short | Top-5 hit rate on the search test set |
| Find, answers with sources | Apple Foundation Models framework (macOS 26) | None | Whether answers cite the right files |

Download rules for the optional models:

- A first-run setup screen asks which tools to turn on and shows each model's size before downloading.
- Downloads resume after interruption and are checksum-verified before first use.
- Weights live in the app's sandbox container (Application Support). Settings shows the disk space
  used and offers Delete and Re-download per model.
- Hosting: prefer Apple-hosted Background Assets, if they fit, so the app itself needs no network
  access. Otherwise add the `com.apple.security.network.client` entitlement, use it only for model
  downloads, and say so in PRIVACY.md. (Verify the current Background Assets terms before choosing.)

## Phases

### 0. Housekeeping
- Untrack the build output in `macos/Packages/FinderCoreFFI/build/` (6 files) and add it to `.gitignore`.
- Update Rust and Swift dependencies (no version released within the last 7 days).
- Rename the user-facing name to QuietClerk: display name, README, docs, menu text. The bundle ID
  `app.mysearchbuddy.mac` stays, because it is tied to the existing App Store record. Rename
  internal targets only if it is cheap; 9 files mention `MySearchBuddy`.
- Fix the README clone URL (`yourusername`).
- Raise the minimum to macOS 26, up from 13.0 (decided 2026-11-26), in the Xcode project and README.

### 1. Find catches up with Spotlight
- PDF text through PDFKit and DOCX text (ZIP + XML), feeding the existing `finder-core` pipeline.
- A search panel opened by a global hotkey, with keyboard-only use, Quick Look, and Reveal in Finder.

### 2. Dictate in Swift
- Port the `local-dictation` behavior: hold or tap the hotkey, a floating panel, copy to the
  clipboard, a 10-minute cap, and no audio saved.
- Add the `com.apple.security.device.audio-input` entitlement.
- Carry over the clinical vocabulary prompt and the custom term list.
- Version 1 copies to the clipboard only. Auto-paste into other apps needs Accessibility access;
  check whether the App Store sandbox allows it before promising it.
- Build the medical-term test set (recorded synthetic dictations, no patient data) and compare
  Apple's recognizer with Whisper large-v3-turbo. Add the optional Whisper download only if it wins clearly.

### 3. Find by meaning
- Store on-device embeddings alongside the Tantivy index, using hybrid keyword and meaning ranking.
- An answer view that quotes the passage and links each source file.
- A test set of 20 real-style queries over a sample folder; target the right file in the top 5 for 18 of the 20.

### 4. Models and setup
- The setup screen, download manager, and model section in Settings, following the rules above.

### 5. Subscription and listing
- A new StoreKit subscription at the new price, monthly and yearly, with a free trial.
- App Store Connect: name "QuietClerk", subtitle "Private Search & Dictation" (26 of 30 characters),
  new screenshots, and an unchanged privacy label.

### 6. Release
- TestFlight with a few clinicians and a lawyer, then App Store review with notes explaining the
  optional model download.

## Acceptance checks

- The app bundle contains no model weights.
- Dictation's word error rate on the medical-term test set is no worse than `local-dictation`'s.
- Find puts the right file in the top 5 for at least 18 of 20 test queries.
- With network access blocked, both tools work fully after setup.
- The privacy label remains "Data Not Collected."

## Decisions

- 2026-11-26: minimum macOS 26, so both tools can use Apple's system models with no download.
- 2026-11-26: the repo stays public; readable source backs the privacy claim.

## Open questions

1. Apple-hosted Background Assets, or a network entitlement for the optional downloads?
2. Is auto-paste allowed in the sandbox, or does Dictate stay copy-only?
3. iOS: deferred until the Mac app has paying users.

## Name check (2026-11-25)

- App Store (Mac and iOS): no app named QuietClerk.
- `quietclerk.app` had no DNS records; `quietclerk.com` is registered by someone else.
- USPTO trademark search: no mark containing or starting with "QuietClerk." "Clerk" is crowded in
  software (for example LAWCLERK, CITECLERK pending, CITATIONCLERK pending, DIGITAL CLERK,
  and CLERK itself), so "Quiet" carries the distinction. This is a screen, not legal clearance; have
  an attorney run a clearance search before filing.
