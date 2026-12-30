# Privacy Policy

_Last updated: 2026-12-29_

QuietClerk is developed and published by Codeaccelerate LLC. It is built for people who care about privacy. The app performs every indexing and search operation locally on your Mac, and it never sends filenames, file contents, metadata, or usage analytics to Codeaccelerate or anyone else. (If you choose to index a network volume, macOS exchanges file requests and data with that file server, as it does for any app reading files there.)

## What data we collect

We do **not** collect personal data. The app does not transmit any data to external servers, does not use third-party analytics or advertising SDKs, and does not perform telemetry of any kind.

## How the app accesses your files

- You explicitly choose the folders to index via `NSOpenPanel`.
- The app stores Apple security-scoped bookmarks so it can re-open those folders inside the App Sandbox without requesting broader permissions.
- No hidden permissions are requested; you can revoke access at any time from the in-app settings.

## Local storage

- Indexed data (Tantivy indexes and metadata caches) are stored locally on disk within the app’s sandbox container.
- Text inside PDF, Word, PowerPoint (including speaker notes) and Excel files is extracted by a helper process bundled inside the app. The helper is sandboxed with no file and no network access: QuietClerk reads the document and passes its contents to the helper, which returns the text. Nothing leaves your Mac.
- QuietClerk never downloads cloud-only files (iCloud Drive, OneDrive, Dropbox placeholders) to index them; they are indexed by name until you download them. When you open or preview a cloud-only file, it asks first; if you choose Download, macOS and your cloud service fetch that one file, not QuietClerk itself. Once a file is handed to another app or to Quick Look, macOS and that app decide whether to download it.
- To sort results, the index also stores each file's creation date and Date Added, and the app reads Finder's last-opened date from the file when you sort by it. These dates stay on your Mac like everything else.
- Removing a folder takes its files out of search at once, except files that another saved location also includes. Their names and text stay in the index on your Mac until the index is rebuilt; the remove dialog offers to do that immediately. Replacing an unavailable folder with a different one through Reconnect works the same way: the old folder's names and text stay in the index until it is rebuilt. A rebuild indexes every remaining location QuietClerk can reach, so files inside another saved location stay indexed; a saved location that is unavailable at the time (for example on a disconnected drive) is indexed again when it returns.
- QuietClerk changes your own files only when you choose to: Move to Trash moves a file to the Trash, Free Up Space removes a cloud file's local copy, and Download fetches one. Copy puts a file on the system clipboard, where other apps can read it, and Share sends it through the service you choose.
- You can delete the index at any time from the settings screen; the app will remove the on-disk files.

## Networking

- Indexing and search run entirely on your Mac, and the app makes no network requests of its own: no telemetry, analytics or uploads. You can verify this in the code in this public repository.
- macOS itself uses the network for App Store purchases and subscription checks (StoreKit), and for any network volume you choose to index. Those requests are made by the system, not sent to us.

## Third-party services

- We do not embed third-party SDKs that collect data.
- Open-source dependencies are limited to the licenses CI allows in `deny.toml`: MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause, ISC, Unicode-3.0, Unlicense, CC0-1.0, Zlib, and MPL-2.0 (file-level copyleft). Strong copyleft licenses such as GPL, LGPL and AGPL are excluded to avoid distribution conflicts.

## Contact

Questions about privacy? Email david at codeaccelerate.com.

Please do not send personal or sensitive data when contacting us.
