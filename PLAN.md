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
- Rename to QuietClerk everywhere: display name, targets, schemes, README, docs, menu text
  (9 files mention `MySearchBuddy`).
- New bundle ID `app.quietclerk.mac` (proposed, mirroring the old `app.mysearchbuddy.mac`), signed
  with the Codeaccelerate LLC team, not the personal team.
- Update the README's commercial-use section and PRIVACY.md to name Codeaccelerate LLC as the seller.
- Fix the README clone URL (`yourusername`).
- Raise the minimum to macOS 26, up from 13.0 (decided 2026-11-26), in the Xcode project and README.

### 1. Find catches up with Spotlight
- PDF text through PDFKit and DOCX text (ZIP + XML), feeding the existing `finder-core` pipeline.
- A search panel opened by a global hotkey, with keyboard-only use, Quick Look, and Reveal in Finder.
- Built (2026-11-28): parsing runs in a sandboxed XPC helper with no file or network access (owner
  decision, so a hostile or broken document cannot crash the app); folder filtering happens inside
  the index query. Later: DOC/RTF/ODT, DOCX headers and footnotes, OCR for scanned PDFs.
- Built (2026-12-30): PowerPoint (slides, SmartArt, speaker notes) and Excel (text cells, sheet names)
  text. Not read: numbers, charts, comments, authors, and the old PPT and XLS formats.
- Built (2026-11-29): a menu-bar item (Find, main window, Settings, Quit; the Dock icon stays for
  now) and result sorting by relevance, Modified, Created, Date Added and Last Opened. Date sorts
  rank every match in the index; Last Opened (Finder's date, read at search time because it changes
  without the file changing) orders the 1,000 best matches. Access time is not offered: indexing
  reads every file and moves it.
- Later, not planned: Finder tag search. Few people use tags, and a tag edit does not change a
  file's modification date, so keeping tags current would mean re-reading a file's whole text on
  any metadata change (owner decision, 2026-11-29).

### 2. Dictate in Swift
- Port the `local-dictation` behavior: hold or tap the hotkey, a floating panel, copy to the
  clipboard, a 10-minute cap, and no audio saved.
- Add the `com.apple.security.device.audio-input` entitlement.
- Carry over the clinical vocabulary prompt and the custom term list.
- Version 1 copies to the clipboard only. Auto-paste into other apps needs Accessibility access;
  check whether the App Store sandbox allows it before promising it.
- Release 1.0 is Find only; Dictate ships in a later update under the same subscription (owner
  decision, 2026-11-30).
- Menu bar (owner decision, 2026-11-30; replaces the separate Dictate item decided 2026-11-29): one
  QuietClerk icon. Start Dictation is in its menu and on a toggle hotkey. While recording, the icon
  turns into a red mic with the elapsed time and counts down near the 10-minute cap; one click on
  it stops, and Esc cancels and discards.
- History (owner decision, 2026-11-30): pinned snippets are kept until unpinned, can be edited and
  given a short title. Unpinned dictations follow a retention setting (Off, 7 days, 30 days,
  Forever; default 30 days). The menu shows pinned snippets, then the 10 most recent, then
  "All Dictations…" (a window with search, edit and delete). Clicking an item copies it, and
  copied text is hidden from clipboard-history apps by default. Dictations may also be searchable
  in Find, provided expired or deleted ones leave the index. PRIVACY.md must describe this storage
  when Dictate ships. Voice commands that control other
  apps ("Mac commands") need Accessibility access, which the App Store sandbox likely does not
  allow; sandbox-friendly options are running the user's own Shortcuts or user-installed scripts.
  Commands stay out of the listing and the paywall until this is settled (owner decision,
  2026-11-29), and Dictate stays out of them until it ships.
- Build the medical-term test set (recorded synthetic dictations, no patient data) and compare
  Apple's recognizer with Whisper large-v3-turbo. Add the optional Whisper download only if it wins clearly.

### 3. Find by meaning
- Store on-device embeddings alongside the Tantivy index, using hybrid keyword and meaning ranking.
- An answer view that quotes the passage and links each source file.
- A test set of 20 real-style queries over a sample folder; target the right file in the top 5 for 18 of the 20.

### 4. Models and setup
- The setup screen, download manager, and model section in Settings, following the rules above.

### 5. Subscription and listing
- A new app record in the Codeaccelerate LLC App Store Connect account
  (the same account as Across the Table), with the new bundle ID.
- A new StoreKit subscription group at the new price, monthly and yearly, with a free trial. Product
  IDs under the new bundle ID; the old `com.mysearchbuddy.subscription.yearly` is not reused.
- Pricing model (owner decision, 2026-11-29): one subscription, yearly (primary) and monthly, with a
  free trial of 1–2 weeks. Dictate joins the same subscription when it ships rather than a
  separate tier; existing subscribers keep their price if the price later rises.
- Listing: name "QuietClerk", subtitle "Private Search & Dictation" (26 of 30 characters), new
  screenshots, and privacy label "Data Not Collected."
- Once QuietClerk is live, remove My Search Buddy from sale in the personal account, then let the
  personal developer membership lapse if nothing else is published there.

### 6. Release
- TestFlight with a few clinicians and a lawyer, then App Store review with notes explaining the
  optional model download.
- Done (2026-11-29): `debugBypassPaywall` is Debug-only (Release, used by Archive, never skips the
  paywall). Products: `app.quietclerk.subscription.yearly` and `.monthly`; the paywall reads trial
  terms from the App Store. The App Store Connect release gate is in TESTFLIGHT_DISTRIBUTION.md.

## Acceptance checks

- The app bundle contains no model weights.
- Dictation's word error rate on the medical-term test set is no worse than `local-dictation`'s.
- Find puts the right file in the top 5 for at least 18 of 20 test queries.
- With network access blocked, both tools work fully after setup.
- The privacy label remains "Data Not Collected."

## Decisions

- 2026-11-26: minimum macOS 26, so both tools can use Apple's system models with no download.
- 2026-11-26: the repo stays public; readable source backs the privacy claim.
- 2026-11-26: publish QuietClerk as a new app under Codeaccelerate LLC rather than transferring
  My Search Buddy from the personal account. It had no subscribers, so nothing carries over, and a
  fresh record avoids the transfer and subscription-key steps.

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
